// 消息中心（对齐抖音消息页）：顶部朋友头像 → 互动/粉丝/系统/私信入口 → 点进分类二级页。
// 全部内容在同一个 ScrollView 里滚动，分类入口不固定在顶部。
// Duo：根页通过 Dock 切换栏目；详情返回走系统 toolbar 或左缘手势。
import SwiftUI
import WebKit
import CryptoKit

struct DYCachedNoticePage: Codable, Equatable {
    var items: [DYNotice] = []
    var maxTime = 0
    var hasMore = true
}

/// 消息按登录会话分区缓存；只保存会话的哈希，不保存 cookie/token。
@MainActor
final class DYMessageCache: ObservableObject {
    static let shared = DYMessageCache()
    /// 当前打开的会话；root 与「陌生人消息」二级页共用同一份状态
    @Published var selectedChat: DYConversationRow?
    /// Memory-only route for a banner tap. Not part of the saved snapshot.
    @Published var directRouteID: String?
    /// 陌生人二级列表（网页展开陌生人面板后读出的每个人）与总未读
    @Published var strangerRows: [DYConversationRow] = []
    @Published var strangerUnread: Int?
    /// 主列表里「我没关注」的单聊：抖音网页把它们混在普通会话里，按官方 App 归到陌生人
    @Published var unfollowedRows: [DYConversationRow] = []
    /// sec_uid → follow_status（0 未关注 / 1 已关注 / 2 互关），落盘让下次进来分类不闪
    @Published var follow: [String: Int] = [:]
    /// sec_uid → follower_status（对方有没有关注我：0 没有 / >0 关注了我）。和 follow 同一次请求拿到。
    @Published var follower: [String: Int] = [:]
    private var followChecked = Set<String>()

    /// 名字旁的关系标签，文案与抖音网页版关注按钮一致（webpack 常量 vc：
    /// Followed「已关注」/ FollowEach「相互关注」/ FollowByOther「回关」= 对方关注了我、我没关注）。
    /// 消息列表里「回关」读起来像按钮，换成「关注了你」，意思相同；「已关注」不打标（默认情况，打了是噪音）。
    /// 对方关注了我（follower_status > 0，含互关）→ 头像上的红心
    func followsMe(_ row: DYConversationRow) -> Bool {
        guard row.kind == 1, let sec = row.sec, !sec.isEmpty else { return false }
        return (follower[sec] ?? 0) > 0 || follow[sec] == 2
    }

    func relationLabel(_ row: DYConversationRow) -> DYRelationLabel? {
        guard row.kind == 1, let sec = row.sec, !sec.isEmpty else { return nil }
        // 「粉丝」已由头像红心表达，名字旁只留「相互关注」
        let label = DYRelationLabel.from(follow: follow[sec], follower: follower[sec])
        return label == .mutual ? label : nil
    }
    /// Local to this account. Hiding never deletes the official conversation or history.
    @Published private(set) var hiddenConversations: [String: DYConversationRow] = [:]

    func hide(_ row: DYConversationRow) {
        hiddenConversations[row.id] = row
        persistHiddenConversations()
    }
    func unhide(_ id: String) {
        guard hiddenConversations.removeValue(forKey: id) != nil else { return }
        persistHiddenConversations()
    }
    func reconcileHiddenConversations(_ rows: [DYConversationRow]) {
        let restored = rows.filter { row in
            hiddenConversations[row.id].map { row.hasNewMessage(since: $0) } ?? false
        }
        guard !restored.isEmpty else { return }
        for row in restored { hiddenConversations.removeValue(forKey: row.id) }
        persistHiddenConversations()
    }
    private func persistHiddenConversations() {
        snapshot.hiddenConversations = hiddenConversations
        save()
    }

    /// 用户删除过的会话：id → 删除时间（秒）。原生列表同步靠它挡住已删会话被重新拉回列表；
    /// 删除之后再有新消息时同步会清掉墓碑让会话回到列表（与官方表现一致）。
    @Published private(set) var deletedConversations: [String: Double] = [:]
    private static let deletedConversationsCap = 500

    func markDeleted(_ id: String) {
        deletedConversations[id] = Date().timeIntervalSince1970
        if deletedConversations.count > Self.deletedConversationsCap {
            let excess = deletedConversations.count - Self.deletedConversationsCap
            for old in deletedConversations.sorted(by: { $0.value < $1.value }).prefix(excess) {
                deletedConversations.removeValue(forKey: old.key)
            }
        }
        persistDeletedConversations()
    }
    func reviveDeleted(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        for id in ids { deletedConversations.removeValue(forKey: id) }
        persistDeletedConversations()
    }
    private func persistDeletedConversations() {
        snapshot.deletedConversations = deletedConversations
        save()
    }

    /// 本机已读标记：进过的会话在同一条最新消息下不再显示未读，不等服务端回写、也不被在途的旧同步覆盖
    private var readMarks = DYConversationReadMarks()
    func isReadLocally(_ rowID: String, lastMessageID: String?) -> Bool {
        readMarks.covers(rowID, lastMessageID: lastMessageID)
    }
    /// 标记会话已读：立即清掉列表角标（缓存与落盘一起），返回清完角标的会话列表
    @discardableResult
    func markConversationReadLocally(_ rowID: String, lastMessageID: String?) -> [DYConversationRow] {
        readMarks.mark(rowID, lastMessageID: lastMessageID)
        var changed = false
        for i in snapshot.conversations.indices where snapshot.conversations[i].id == rowID && !snapshot.conversations[i].badge.isEmpty {
            snapshot.conversations[i].badge = ""
            changed = true
        }
        if changed { save() }
        // 陌生人列表（含「我没关注」的单聊）也清掉这一行，陌生人总未读跟着重算
        clearStrangerBadge(rowID)
        return snapshot.conversations
    }

    /// 陌生人列表里看过的会话：清角标并重算总未读
    func clearStrangerBadge(_ rowID: String) {
        if let i = strangerRows.firstIndex(where: { $0.id == rowID }), !strangerRows[i].badge.isEmpty {
            strangerRows[i].badge = ""
            strangerUnread = strangerRows.reduce(0) { $0 + (Int($1.badge) ?? ($1.badge.isEmpty ? 0 : 1)) }
        }
        if let i = unfollowedRows.firstIndex(where: { $0.id == rowID }), !unfollowedRows[i].badge.isEmpty {
            unfollowedRows[i].badge = ""
        }
    }

    /// 服务端未读可能还没回写（或这次退回了网页列表）：本机看过、且没有更新消息的行不再显示未读
    func applyReadMarks(_ rows: [DYConversationRow]) -> [DYConversationRow] {
        rows.map { r in
            guard !r.badge.isEmpty, readMarks.covers(r.id, lastMessageID: r.lastMessageID) else { return r }
            var r = r; r.badge = ""; return r
        }
    }

    func isUnfollowed(_ row: DYConversationRow) -> Bool {
        guard !row.stranger, row.kind == 1, let sec = row.sec, !sec.isEmpty else { return false }
        return follow[sec] == 0
    }

    /// 原生私信列表：关注关系直接用 im/user/info 带回来的（同官方私信页），不再逐个查网页主页
    func applyFollow(_ pairs: [String: (follow: Int, follower: Int?)]) {
        guard !pairs.isEmpty else { return }
        for (sec, v) in pairs {
            follow[sec] = v.follow
            if let f = v.follower { follower[sec] = f }
            followChecked.insert(sec)
        }
        snapshot.follow = follow; snapshot.follower = follower; save()
        DYLiveModel.log("DDSTRANGER follow via=im-user-info n=\(pairs.count) unfollowed=\(pairs.values.filter { $0.follow == 0 }.count) fans=\(pairs.values.filter { ($0.follower ?? 0) > 0 }.count)")
    }

    /// 查单聊对方的关注关系；每次启动每人只查一次（关注关系可能变）
    func resolveFollow(_ secs: [String]) async {
        let need = Array(Set(secs.filter { !$0.isEmpty && !followChecked.contains($0) }))
        guard !need.isEmpty, let web = chatModel.web else { return }
        let account = scope
        need.forEach { followChecked.insert($0) }
        let js = """
        const out = {};
        await Promise.all(secs.map(async s => {
          try {
            const r = await fetch('/aweme/v1/web/user/profile/other/?device_platform=webapp&aid=6383&sec_user_id=' + encodeURIComponent(s), { credentials: 'include' });
            const u = (JSON.parse(await r.text()) || {}).user || {};
            if (typeof u.follow_status === 'number') out[s] = [u.follow_status, typeof u.follower_status === 'number' ? u.follower_status : -1];
          } catch (e) {}
        }));
        return JSON.stringify(out);
        """
        guard let str = try? await web.callAsyncJavaScript(js, arguments: ["secs": need], contentWorld: .page) as? String,
              let d = str.data(using: .utf8),
              let pairs = try? JSONDecoder().decode([String: [Int]].self, from: d) else {
            if scope == account { need.forEach { followChecked.remove($0) } }
            return
        }
        guard scope == account else { return }
        if pairs.count >= 5, pairs.values.allSatisfy({ $0.first == 0 && ($0.count < 2 || $0[1] <= 0) }) {
            need.forEach { followChecked.remove($0) }
            DYLiveModel.log("DDSTRANGER follow suspicious all-zero n=\(pairs.count) → 丢弃（多半是登录失效或被限流）")
            return
        }
        let m = pairs.compactMapValues { $0.first }
        let fm = pairs.compactMapValues { $0.count > 1 && $0[1] >= 0 ? $0[1] : nil }
        need.filter { m[$0] == nil }.forEach { followChecked.remove($0) }
        follow.merge(m) { _, new in new }
        follower.merge(fm) { _, new in new }
        snapshot.follow = follow; snapshot.follower = follower; save()
        DYLiveModel.log("DDSTRANGER follow resolved=\(m.count) unfollowed=\(m.values.filter { $0 == 0 }.count) fans=\(fm.values.filter { $0 > 0 }.count)")
    }
    struct Snapshot: Codable {
        /// 结构版本：DYNotice 加了 images（评论配图）后升 2；旧文件缺该字段，消息页必须作废重拉
        var v: Int = 1
        /// 3：通知 author 加了 follow/follower（互动消息头像红心 / 粉丝标签），旧缓存没有 → 清一次重拉
        /// 4：@我的（type 45）以前解析成空白「通知」，旧缓存里的这些行要重拉
        static let currentV = 4
        var pages: [String: DYCachedNoticePage] = [:]
        var counts: [Int: Int] = [:]
        var friends: [DYFriend] = []
        var conversations: [DYConversationRow] = []
        var follow: [String: Int]?
        var follower: [String: Int]?
        var friendCursor: String?
        var friendHasMore: Bool?
        var hiddenConversations: [String: DYConversationRow]?
        var deletedConversations: [String: Double]?
    }
    var snapshot = { var s = Snapshot(); s.v = Snapshot.currentV; return s }()
    let chatModel = DouyinWebModel()
    private var retainedChatWeb: WKWebView?
    @Published private(set) var scope = ""
    /// Increments on every real scope change, including a return to a previous account.
    @Published private(set) var scopeGeneration = 0
    /// True only when a Douyin session cookie is present. The cookie value is not stored.
    @Published private(set) var hasSession = false
    var accountScope: String { scope }
    private var refreshing = Set<String>()
    private var lastSavedData: Data?
    /// 缓存落盘：JSON 编码 + 原子写全部放并发队列，主线程不再被几百 KB 的编码/写盘卡住。
    /// 同一时刻只跑一次，期间新的 save() 只更新「待写快照」，结束时写最新那份。
    private let saveQueue = DispatchQueue(label: "ddmsgcache.save", qos: .utility)
    private var savePending: Snapshot?
    private var saveRunning = false
    private var file: URL? {
        #if DEBUG
        if DYMessageFixture.enabled { return nil }
        #endif
        guard !scope.isEmpty else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("message-cache-v3", isDirectory: true).appendingPathComponent(scope + ".json")
    }
    private var scopeCheckedAt = Date.distantPast

    /// 账号缓存目录名：由登录 cookie（sessionid / sessionid_ss / uid_tt）算出，没登录时为 guest 的哈希
    static func scope(of cookies: [HTTPCookie]) -> String {
        let identity = cookies.filter { $0.domain.hasSuffix("douyin.com") && ["sessionid", "sessionid_ss", "uid_tt"].contains($0.name) }
            .sorted { $0.name < $1.name }.map { $0.name + "=" + $0.value }.joined(separator: "|")
        return SHA256.hash(data: Data((identity.isEmpty ? "guest" : identity).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 删掉某个账号在本机的消息相关缓存：通知/会话快照、联系人、原生聊天记录；
    /// 不分账号存的头像昵称、私信图片缓存也一并清掉
    static func purge(scope: String) {
        guard !scope.isEmpty else { return }
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        try? fm.removeItem(at: support.appendingPathComponent("message-cache-v3/\(scope).json"))
        try? fm.removeItem(at: support.appendingPathComponent("people-cache-v1/\(scope).json"))
        let chats = caches.appendingPathComponent("native-chat", isDirectory: true)
        let prefix = scope.replacingOccurrences(of: "[^A-Za-z0-9_]", with: "_", options: .regularExpression) + "_"
        for f in (try? fm.contentsOfDirectory(atPath: chats.path)) ?? [] where f.hasPrefix(prefix) {
            try? fm.removeItem(at: chats.appendingPathComponent(f))
        }
        try? fm.removeItem(at: caches.appendingPathComponent("im-users.json"))
        try? fm.removeItem(at: caches.appendingPathComponent("native-chat-img", isDirectory: true))
        try? fm.removeItem(at: caches.appendingPathComponent("dd-chat-images", isDirectory: true))
        DYLiveModel.log("DDACCOUNT purge caches scope=\(scope.prefix(6))")
    }
    /// 切账号（登录/退出）时调用，下次进信息页重新核对
    func invalidateScope() { scopeCheckedAt = .distantPast }

    func prepare() async {
        #if DEBUG
        if DYMessageFixture.enabled {
            if scope != DYMessageFixture.scope {
                scope = DYMessageFixture.scope
                snapshot = Snapshot()
                selectedChat = nil; strangerRows = []; strangerUnread = nil; unfollowedRows = []
                follow = [:]; follower = [:]; followChecked = []; hiddenConversations = [:]
                deletedConversations = [:]
            }
            return
        }
        #endif
        // 进信息页的首屏要快：同一账号刚确认过（5 分钟内）就直接用缓存，不再读全部 cookie
        // （getAllCookies + 哈希实测占首屏 ~100ms，是「点信息要卡一下」的主要来源）
        if !scope.isEmpty, Date().timeIntervalSince(scopeCheckedAt) < 300 {
            DYPeopleCache.shared.activate(scope: scope)
            return
        }
        defer { scopeCheckedAt = Date() }
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        let next = Self.scope(of: cookies)
        hasSession = next != Self.scope(of: [])
        guard next != scope else { DYPeopleCache.shared.activate(scope: scope); return }
        let changingAccount = !scope.isEmpty
        scope = next
        scopeGeneration &+= 1
        var fresh = Snapshot(); fresh.v = Snapshot.currentV
        snapshot = fresh; lastSavedData = nil
        // 读盘 + JSON 解码放后台：快照含会话、好友与各分组通知，几百 KB～几 MB，
        // 原来在主线程同步读，是「点信息页先卡一下」的另一半来源。
        var loaded: (snapshot: Snapshot, data: Data)?
        if let file {
            loaded = await Task.detached(priority: .userInitiated) { () -> (Snapshot, Data)? in
                guard let data = try? Data(contentsOf: file),
                      let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
                return (snap, data)
            }.value
        }
        // 解码期间又切了账号（退出/换号）：这次读到的快照属于上一个账号，整份作废
        guard scope == next else { scopeCheckedAt = .distantPast; return }
        if let loaded {
            var cached = loaded.snapshot
            let data = loaded.data
            if cached.v < Snapshot.currentV {
                // 旧缓存的评论通知没有 images 字段且 refresh 不会重取老通知：作废消息页重拉（朋友/会话历史保留）
                cached.pages = [:]
                cached.v = Snapshot.currentV
                DYLiveModel.log("DDMSGCACHE schema v<\(Snapshot.currentV) → pages cleared")
            }
            snapshot = cached; lastSavedData = data
            // 旧版写进缓存的 ddimg:// 头像还原成原地址：原生列表加载不了 ddimg，那 20 个好友头像就是这么空的
            var repaired = 0
            for i in snapshot.conversations.indices {
                let fixed = DYChatImageCache.originalURL(snapshot.conversations[i].avatar)
                if fixed != snapshot.conversations[i].avatar { snapshot.conversations[i].avatar = fixed; repaired += 1 }
            }
            if repaired > 0 { lastSavedData = nil; save(); DYLiveModel.log("DDMSGCACHE repaired ddimg avatars=\(repaired)") }
        }
        selectedChat = nil; strangerRows = []; strangerUnread = nil; lastNoticeBadge = nil; unfollowedRows = []
        follow = snapshot.follow ?? [:]; follower = snapshot.follower ?? [:]; followChecked = []
        hiddenConversations = snapshot.hiddenConversations ?? [:]
        deletedConversations = snapshot.deletedConversations ?? [:]
        readMarks = DYConversationReadMarks()
        DYPeopleCache.shared.activate(scope: scope)
        if !DYPeopleCache.shared.hasFriendsSnapshot && !snapshot.friends.isEmpty {
            DYPeopleCache.shared.mergeFriends(snapshot.friends, scope: scope)
        }
        if changingAccount {
            // 丢弃旧账号的DOM，避免新scope误读取旧页面；视图用scope作为实例ID重建。
            let old = chatModel.web
            old?.stopLoading()
            old?.removeFromSuperview()
            chatModel.web = nil
            retainedChatWeb = nil
            DYChatWebSession.shared.noteAccountReset()
            DYLiveModel.log("DDMSGSCOPE account changed → chat web reset")
        }
    }
    func retainChat() { retainedChatWeb = chatModel.web }
    func save() {
        guard file != nil else { return }
        savePending = snapshot
        startSaveIfNeeded()
    }

    /// 只在主线程调用（DYMessageCache 是 @MainActor）
    private func startSaveIfNeeded() {
        guard !saveRunning, let snap = savePending, let url = file else { return }
        saveRunning = true
        savePending = nil
        let previous = lastSavedData
        saveQueue.async { [weak self] in
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            let data = try? encoder.encode(snap)
            if let data, data != previous {
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch { DYLiveModel.log("DDMSGCACHE save failed") }
            }
            DispatchQueue.main.async {
                // 回到主线程才能碰 @MainActor 状态（assumeIsolated 是本工程在 GCD 回调里统一的写法）
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let data, data != previous { self.lastSavedData = data }
                    self.saveRunning = false
                    if self.savePending != nil { self.startSaveIfNeeded() }
                }
            }
        }
    }
    func page(_ group: Int) -> DYCachedNoticePage? { snapshot.pages[String(group)] }
    func refresh(_ group: Int, bridge: DouyinBridge) async throws -> DYCachedNoticePage {
        let account = scope, key = scope + "|" + String(group)
        if refreshing.contains(key) { return page(group) ?? DYCachedNoticePage() }
        refreshing.insert(key)
        defer { refreshing.remove(key) }
        let old = page(group)
        let boundary = Int(old?.items.map(\.time).max() ?? 0)
        let known = Set(old?.items.map(\.id) ?? [])
        var incoming: [DYNotice] = []
        var cursor = 0
        var initialCursor = 0
        var initialMore = false
        for batch in 0..<12 {
            let fresh = try await bridge.notices(group: group, maxTime: cursor, minTime: boundary)
            guard scope == account else { throw CancellationError() }
            // 翻页游标要停在「已拉到的最后一页」之后：以前只记第 1 页的游标，空缓存首拉 3 页后，
            // 下滑分页从第 2 页重拉 → 全是已有的 → 列表不增长、转圈不再触发，就卡在第一屏
            if batch == 0 || old == nil { initialCursor = fresh.maxTime; initialMore = fresh.hasMore }
            incoming.append(contentsOf: fresh.items)
            if !fresh.hasMore || fresh.items.isEmpty || fresh.maxTime == cursor || fresh.items.contains(where: { known.contains($0.id) }) { break }
            // 没有缓存（或缓存不足一页）时也要连拉几页：抖音单页只给 10 条，
            // 首屏给到 3 页（约 30 条）够填满一屏，再往下由用户下滑分页继续。
            if old == nil && batch >= 2 { break }
            cursor = fresh.maxTime
        }
        var byID = Dictionary((old?.items ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for notice in incoming { byID[notice.id] = notice }
        let merged = Array(byID.values.sorted { $0.time == $1.time ? $0.id > $1.id : $0.time > $1.time }.prefix(500))
        let result = DYCachedNoticePage(items: merged, maxTime: old?.maxTime ?? initialCursor, hasMore: old?.hasMore ?? initialMore)
        if page(group) != result { snapshot.pages[String(group)] = result; save() }
        DYLiveModel.log("DDMSGCACHE refresh group=\(group) min=\(boundary) new=\(incoming.filter { !known.contains($0.id) }.count) cached=\(merged.count)")
        return result
    }
    func store(_ page: DYCachedNoticePage, group: Int) { snapshot.pages[String(group)] = page; save() }
    /// 刚标已读的分组 → 时间。抖音标已读后未读数接口要过一会才归零，期间以本地 0 为准，
    /// 否则返回后角标还在，要再点进别的分类（再触发一次刷新）才清掉。
    private var justRead: [Int: Date] = [:]
    /// 服务端未读数 → 显示用：刚读过的分组在 30 秒内按 0 显示
    func applyReadMask(_ server: [Int: Int]) -> [Int: Int] {
        let now = Date()
        justRead = justRead.filter { now.timeIntervalSince($0.value) < 30 }
        var out = server
        for g in justRead.keys { out[g] = 0 }
        return out
    }
    /// 上一次成功拉到的通知未读数（入口红点用；接口失败时沿用）
    var lastNoticeBadge: Int?
    /// 首页 / 导航胶囊「信息」角标里的私信未读：只算好友会话。
    /// 陌生人和「我没关注」的会话只在信息页的陌生人入口上提示，不进首页角标
    var conversationUnread: Int {
        func n(_ r: DYConversationRow) -> Int { Int(r.badge) ?? (r.badge.isEmpty ? 0 : 1) }
        return snapshot.conversations
            .filter { hiddenConversations[$0.id] == nil && $0.muted != true && !$0.stranger && !isUnfollowed($0) }
            .reduce(0) { $0 + n($1) }
    }
    /// 底栏「信息」总角标：刚读过的分组从总数里扣掉（总数 700 是服务端合计，同样滞后）
    func maskedBadge(_ groups: [DYNoticeCount]) -> Int {
        let raw = Dictionary(groups.map { ($0.group, $0.count) }, uniquingKeysWith: { a, _ in a })
        let masked = applyReadMask(raw)
        let parts = [DYNoticeGroup.comment, .digg, .fans, .system].map(\.rawValue)
        let cleared = parts.reduce(0) { $0 + ((raw[$1] ?? 0) - (masked[$1] ?? 0)) }
        if let all = raw[DYNoticeGroup.all.rawValue] { return max(0, all - cleared) }
        return parts.reduce(0) { $0 + (masked[$1] ?? 0) }
    }
    /// 退出分类时先在本地把角标清零（立即生效），再去服务端标已读
    func clearCountsLocally(_ groups: Set<Int>) {
        guard !groups.isEmpty else { return }
        let now = Date()
        for g in groups { justRead[g] = now; snapshot.counts[g] = 0 }
    }
    func markReadAfterExit(_ groups: Set<Int>, bridge: DouyinBridge) async {
        clearCountsLocally(groups)
        for group in groups {
            do {
                _ = try await bridge.notices(group: group, maxTime: 0, markRead: true)
                let groupKey = String(group)
                for key in Array(snapshot.pages.keys) {
                    guard var page = snapshot.pages[key] else { continue }
                    let matchesKey = key == groupKey
                    for i in page.items.indices {
                        let type = page.items[i].type
                        if matchesKey || (group, type) == (2, 31) || (group, type) == (3, 41) || (group, type) == (401, 33) {
                            page.items[i].hasRead = true
                        }
                    }
                    snapshot.pages[key] = page
                }
                DYLiveModel.log("DDNOTICE read-on-exit group=\(group)")
            } catch { DYLiveModel.log("DDNOTICE read-on-exit failed group=\(group)") }
        }
        if let values = try? await bridge.noticeCounts() {
            snapshot.counts = applyReadMask(Dictionary(values.map { ($0.group, $0.count) }, uniquingKeysWith: { a, _ in a }))
        }
        save()
    }
}

/// 本机已读标记：会话 id → 已读到的最新消息 id。最新消息没有超过标记时，列表不显示未读。
struct DYConversationReadMarks {
    private var marks: [String: String] = [:]
    mutating func mark(_ id: String, lastMessageID: String?) {
        let new = lastMessageID ?? ""
        if let old = marks[id], !Self.isNewer(new, than: old) { return }
        marks[id] = new
    }
    func covers(_ id: String, lastMessageID: String?) -> Bool {
        guard let seen = marks[id] else { return false }
        return !Self.isNewer(lastMessageID ?? "", than: seen)
    }
    private static func isNewer(_ a: String, than b: String) -> Bool {
        if let x = UInt64(a), let y = UInt64(b) { return x > y }
        return a != b
    }
}

struct DYConversationRow: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    /// var：网页图片缓存改写过的 ddimg:// 地址要还原成原地址（见 DYChatImageCache.originalURL）
    var avatar: String?
    let preview: String
    let time: String
    var badge: String
    let index: String
    /// true = 行在网页「陌生人面板」里（打开时要先展开面板）
    let stranger: Bool
    /// 网页 IM 会话类型：1 单聊 / 2 群聊
    var kind: Int?
    /// 单聊对方 sec_uid，用来查关注关系
    var sec: String?
    var observedAt: Double? = nil
    var streak: DYConversationStreak?
    var isPinned: Bool?
    /// Server message time (seconds since 1970), independent of relative labels.
    var lastMessageTime: Double?
    var lastMessageID: String?
    /// 免打扰：列表照样显示未读数，但不计入「信息」入口红点（同官方）
    var muted: Bool?
}

extension DYConversationRow {
    /// Ignore clock labels, read receipts, pin/name/avatar changes and older pages.
    func hasNewMessage(since hidden: DYConversationRow) -> Bool {
        if let current = lastMessageTime, let previous = hidden.lastMessageTime {
            if current != previous { return current > previous }
        }
        if let current = lastMessageID, let previous = hidden.lastMessageID,
           !current.isEmpty, !previous.isEmpty { return current != previous }
        return preview != hidden.preview || (Int(badge) ?? 0) > (Int(hidden.badge) ?? 0)
    }

    var sortTime: Double { sortTime(at: Date()) }
    func sortTime(at now: Date) -> Double {
        if let lastMessageTime, lastMessageTime.isFinite, lastMessageTime > 0 { return lastMessageTime }
        let captured = observedAt.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        return Self.parseTime(time, now: captured ?? now)
    }

    static func parseTime(_ value: String, now: Date) -> Double {
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return 0 }
        let cal = Calendar.current
        let day = cal.startOfDay(for: now)
        func groups(_ pattern: String) -> [Int]? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
                  m.range.length == (t as NSString).length else { return nil }
            return (1..<m.numberOfRanges).map { i in
                m.range(at: i).location == NSNotFound ? -1 : Int((t as NSString).substring(with: m.range(at: i))) ?? -1
            }
        }
        func clock(_ base: Date, _ h: Int, _ m: Int) -> Double {
            guard (0...23).contains(h), (0...59).contains(m) else { return 0 }
            return cal.date(bySettingHour: h, minute: m, second: 0, of: base)?.timeIntervalSince1970 ?? 0
        }
        if ["现在", "刚刚", "刚才"].contains(t) { return now.timeIntervalSince1970 }
        if let p = groups(#"^(\d+)\s*秒前$"#) { return now.timeIntervalSince1970 - Double(p[0]) }
        if let p = groups(#"^(\d+)\s*分钟前$"#) { return now.timeIntervalSince1970 - Double(p[0]) * 60 }
        if let p = groups(#"^(\d+)\s*小时前$"#) { return now.timeIntervalSince1970 - Double(p[0]) * 3600 }
        if let p = groups(#"^(\d+)\s*天前$"#) { return cal.date(byAdding: .day, value: -p[0], to: day)?.timeIntervalSince1970 ?? 0 }
        for (prefix, days) in [("今天", 0), ("昨天", -1), ("前天", -2)] where t.hasPrefix(prefix) {
            guard let base = cal.date(byAdding: .day, value: days, to: day) else { return 0 }
            let rest = String(t.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty { return base.timeIntervalSince1970 }
            let p = rest.split(separator: ":").compactMap { Int($0) }
            return p.count == 2 ? clock(base, p[0], p[1]) : 0
        }
        if let p = groups(#"^(\d{1,2}):(\d{2})$"#) {
            let ts = clock(day, p[0], p[1])
            if ts > now.timeIntervalSince1970 + 3600, let yesterday = cal.date(byAdding: .day, value: -1, to: day) { return clock(yesterday, p[0], p[1]) }
            return ts
        }
        if let p = groups(#"^(?:(\d{4})[/-])?(\d{1,2})[/-](\d{1,2})(?:\s+(\d{1,2}):(\d{2}))?$"#) {
            var year = p[0] >= 0 ? p[0] : cal.component(.year, from: now)
            func date(_ y: Int) -> Date? {
                let c = DateComponents(year: y, month: p[1], day: p[2], hour: p[3] >= 0 ? p[3] : 0, minute: p[4] >= 0 ? p[4] : 0)
                guard let d = cal.date(from: c), cal.component(.month, from: d) == p[1], cal.component(.day, from: d) == p[2] else { return nil }
                return d
            }
            guard var d = date(year) else { return 0 }
            if p[0] < 0, d > now { year -= 1; guard let last = date(year) else { return 0 }; d = last }
            return d.timeIntervalSince1970
        }
        // 未识别的时间排最后，不能回退成“现在”。
        return 0
    }
    static func byTimeDesc(_ a: DYConversationRow, _ b: DYConversationRow) -> Bool {
        if (a.isPinned == true) != (b.isPinned == true) { return a.isPinned == true }
        let now = Date(), first = a.sortTime(at: now), second = b.sortTime(at: now)
        return first != second ? first > second : a.id < b.id
    }
}

enum DYNoticeGroup: Int, CaseIterable, Identifiable {
    case all = 700
    case comment = 2
    case digg = 3
    /// @我的
    case at = 6
    case fans = 401
    case system = 961
    /// 推荐：分组号不固定，由 notice/count 的 interactive_group（type "26"）下发；这里只是占位键
    case recommend = -26

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .all: "全部"
        case .comment: "评论"
        case .digg: "赞"
        case .at: "@我的"
        case .fans: "粉丝"
        case .system: "系统"
        case .recommend: "推荐"
        }
    }

    /// 实际请求 / 缓存用的分组号。推荐没拿到服务端分组号时退回 700，再在本地只留推荐类条目
    var requestGroup: Int {
        guard self == .recommend else { return rawValue }
        return DYNoticeGroupMap.group(forType: "26") ?? DYNoticeGroup.all.rawValue
    }
    /// 推荐退回 700 时要本地过滤
    var filtersLocally: Bool { self == .recommend && DYNoticeGroupMap.group(forType: "26") == nil }

    /// 在这个筛选里看过，退出时也要标已读的分组（互动页本身的 2/3 由路由给）
    var extraReadGroups: [Int] {
        switch self {
        case .at: [DYNoticeGroup.at.rawValue]
        case .fans: [DYNoticeGroup.fans.rawValue]
        case .recommend: DYNoticeGroupMap.group(forType: "26").map { [$0] } ?? []
        default: []
        }
    }
}

/// 网页版 notice/count 下发的 interactive_group（[{type:"26", group:N}]）：推荐等动态分组号。存 UserDefaults，下次启动直接可用
enum DYNoticeGroupMap {
    private static let key = "douduo_notice_group_map_v1"
    static func group(forType t: String) -> Int? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Int])?[t]
    }
    static func update(_ pairs: [DYNoticeInteractiveGroup]) {
        guard !pairs.isEmpty else { return }
        var m = (UserDefaults.standard.dictionary(forKey: key) as? [String: Int]) ?? [:]
        for p in pairs where p.group != 0 { m[p.type] = p.group }
        UserDefaults.standard.set(m, forKey: key)
    }
}

/// 消息二级页
enum DYMsgRoute: Hashable {
    case interactive, fans, system, stranger

    var title: String {
        switch self {
        case .interactive: "互动消息"
        case .fans: "粉丝消息"
        case .system: "系统通知"
        case .stranger: "陌生人消息"
        }
    }

    /// 退出分类要标已读的服务端分组号
    var readGroups: [Int] {
        switch self {
        case .interactive: [2, 3]
        case .fans: [401]
        case .system: [961]
        case .stranger: []
        }
    }

    /// 标题下拉可切的接口分组（互动页 = 全部/评论/赞）
    var filters: [DYNoticeGroup] {
        switch self {
        // 对齐网页版「互动消息」下拉：全部 / 粉丝 / @我的 / 评论 / 赞 / 推荐（网页版本身也不显示「弹幕」）
        case .interactive: [.all, .fans, .at, .comment, .digg, .recommend]
        case .fans: [.fans]
        case .system: [.system]
        case .stranger: []
        }
    }

    func filterTitle(_ g: DYNoticeGroup) -> String {
        guard self == .interactive else { return title }
        switch g {
        case .all, .system: return "全部互动"
        default: return g.title
        }
    }
}

/// notice 列表里的 type（不是 group）：31 评论 / 41 赞 / 45 @ / 9009 推荐 / 33 关注
enum DYNoticeKind {
    static let follow = 33
    static let mention = 45
    /// 网页版 I6：RECOMMEND 9009 / FOLLOW_RECOMMEND 9002 / FOLLOW_DIGG_RECOMMEND 514 / FOLLOWER_DIGG_RECOMMEND 9067
    static let recommend: Set<Int> = [9009, 9002, 514, 9067]
    static func isInteractive(_ n: DYNotice) -> Bool {
        n.type != follow && (n.author != nil || (n.awemeID ?? "").isEmpty == false)
    }
}

// MARK: - 根页

struct DYMessagesScreen: View {
    @Environment(\.dismiss) private var dismissRoot
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(DDChromeMode.key) private var chromeModeRaw = DDChromeMode.classic.rawValue
    @AppStorage(DYConceptMetrics.capsuleLeftKey) private var capsuleLeftSetting = false
    /// 设置「胶囊靠左」：信息 / 我的页的胶囊和内容留白跟着换边（TikTok 概念版不参与）
    private var conceptCapsuleLeft: Bool { capsuleLeftSetting && chromeModeRaw == DDChromeMode.conceptRail.rawValue }
    /// 设置「胶囊靠左」：简洁 / 极简的侧栏换到左边（概念模式另走 conceptCapsuleLeft）
    private var simpleCapsuleLeft: Bool {
        capsuleLeftSetting && (chromeModeRaw == DDChromeMode.rail.rawValue || chromeModeRaw == DDChromeMode.minimal.rawValue)
    }
    let bridge: DouyinBridge
    var onClose: (() -> Void)? = nil
    /// 右侧栏底部「我的」：给了 mineContent 就在信息页里原地切换（不跳页）；只给 onMine 则交外层处理
    var onMine: (() -> Void)? = nil
    /// 「我的」页内容（简洁/极简模式：跟信息页融合，共用右侧栏，点返回回到信息）
    var mineContent: AnyView? = nil
    /// 打开时先显示哪一页：点「我的」进来就是「我的」，点「信息」进来就是信息
    var startsOnMine = false
    /// 概念简洁：右下角换成首页那根导航胶囊（推荐 / 直播 / 信息 / 我的 / 更多），参数 = 当前是否在「我的」、切信息/我的
    var conceptNav: ((Bool, Int, @escaping (Bool) -> Void) -> AnyView)? = nil
    /// 用户在页内切过就以它为准；没切过时按 startsOnMine 决定。不用 onAppear 再改：
    /// 有的系统版本上那一下没生效，点「我的」进来停在了信息页
    @State private var mineChoice: Bool?
    private var showingMine: Bool {
        get { mineChoice ?? (startsOnMine && mineContent != nil) }
        nonmutating set { mineChoice = newValue }
    }
    /// 「我的」第一次切过去后就常驻（隐藏而不销毁），之后信息 ⇄ 我的来回切不再重建、不重拉资料和作品
    @State private var mineMounted = false
    let onWeb: (URL) -> Void
    var forwardedShare: DYForwardReceipt? = nil

    @State private var navigation = DYMessageNavigation()
    @State private var visitedRoutes: Set<DYMsgRoute> = []
    @State private var openingChat: String?
    /// 网页 DOM 真的切到这条会话了没有：没切之前用原生遮罩盖住，避免闪一下会话列表
    @State private var chatDOMReady = true
    /// 上次离开这条会话时截的聊天画面：网页切会话期间先铺这张，像微信一样点进去立刻有内容
    @State private var chatPlaceholder: UIImage?
    /// 最近一次打开会话有没有用上快照（给 UI 测试读；转场很快，测试抓不到那一下的遮罩）
    @State private var lastOpenUsedSnapshot = false
    @State private var chatSurfaceActive = false
    @State private var sidebarVisible = false
    @AppStorage("douyin_message_sidebar_fraction_v1") private var sidebarFraction = 0.36
    @State private var sidebarWidth: CGFloat = 320
    @State private var messageSize: CGSize = .zero
    @State private var messageTopInset: CGFloat = 0
    @State private var isHalfFolded = false
    @StateObject private var composer = DYChatComposerModel()
    /// 原生聊天记录（DYNativeChat.enabled 时代替网页显示）
    @StateObject private var nativeChat = DYNativeChatModel()
    /// 原生输入框实际高度（多行时会长高）：原生消息列表底部留白跟着它
    @State private var composerBarHeight: CGFloat = 56
    /// 原生聊天：后台接输入框的任务（离开会话即取消，不挡界面）
    @State private var composerAttach: Task<Void, Never>?
    /// 后台私信网页没接上输入框（会话 id）：显示「重试」而不是一直转圈
    @State private var composerAttachFailed: String?
    @State private var composerAttachCode: String?
    /// 键盘在屏幕上的位置（没弹出时为 nil）与聊天窗格的位置：算键盘盖住聊天窗格多少。
    /// 系统自带的键盘避让在这里只让出一小截（真机 / 模拟器都是输入框和最后几条消息被键盘盖住），
    /// 所以按键盘的真实位置把没让够的部分补上。
    @State private var keyboardFrame: CGRect?
    @State private var chatPaneFrame = CGRect.zero
    /// 右侧栏所在容器的高度：键盘弹出会被缩掉一截，贴底排的栏就跟着上移。
    /// 记下没键盘时的高度，缩掉多少补回多少，栏就待在原地。
    /// 底部安全区高度（home 条那段）
    private var keyboardBottomInset: CGFloat {
        chatModel.web?.window?.safeAreaInsets.bottom ?? 0
    }

    private var chatKeyboardOverlap: CGFloat {
        guard navigation.isChat, let keyboardFrame else { return 0 }
        return DYLiveKeyboardLayout.overlap(viewportMinY: chatPaneFrame.minY, viewportMaxY: chatPaneFrame.maxY,
                                            keyboardMinY: keyboardFrame.minY, keyboardMaxY: keyboardFrame.maxY)
    }
    private func noteKeyboard(_ note: Notification, hidden: Bool = false) {
        var frame = hidden ? nil : (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)
        // 通知里是屏幕坐标，聊天窗格量的是窗口坐标：iPad 分屏 / 台前调度时窗口不在屏幕原点，要换算
        if let screenFrame = frame, let window = chatModel.web?.window {
            frame = window.convert(screenFrame, from: window.screen.coordinateSpace)
        }
        let next = frame.flatMap { $0.height > 1 ? $0 : nil }
        guard next != keyboardFrame else { return }
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        withAnimation(.easeOut(duration: min(max(duration, 0.12), 0.35))) { keyboardFrame = next }
        DYLiveModel.log("DDCHATKB keyboard=\(next.map { "\(Int($0.minY))-\(Int($0.maxY))" } ?? "none") pane=\(Int(chatPaneFrame.minY))-\(Int(chatPaneFrame.maxY)) lift=\(Int(chatKeyboardOverlap))")
    }
    @State private var chatAuthor: DYAweme.Author?
    @State private var showChatOptions = false
    @State private var changingConversation: String?
    @State private var deletingConversation: DYConversationRow?
    /// 长按聊天里某条消息后，网页脚本给它打的记号
    @State private var deletingMessageToken: String?
    @State private var actionError: String?
    @State private var openedFromShare = false
    @State private var shareOpenFailed = false
    @State private var shareOpenAttempt = 0
    @State private var handledShareRequest = ""
    private var keepsSharedChatDock: Bool { openedFromShare && DDChromeMode.isClassic(chromeModeRaw) }
    private var compactSidebar: Bool { sidebarVisible && sidebarWidth < 250 }
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @StateObject private var chatModel = DYMessageCache.shared.chatModel
    @State private var viewedGroups: [DYMsgRoute: Set<Int>] = [:]
    @State private var conversations: [DYConversationRow] = []
    @ObservedObject private var cache = DYMessageCache.shared
    private var selectedChat: DYConversationRow? { cache.selectedChat }
    @State private var chatStatus = "正在加载私信…"
    /// 「加载更多会话」进行中 / 网页列表已翻到底
    @State private var loadingMoreConversations = false
    @State private var conversationsExhausted = false
    @State private var autoLoadedMore = false
    /// 聊天里点朋友分享的视频 → 原生播放器（网页 ddMsg 通道触发）
    @State private var videoPlay: DYMessagePlay?
    /// 点分享视频打不开时的短提示
    @State private var videoTip: String?
    /// 私信里点开的图片（原生看大图）
    @State private var photo: DYPhotoViewerTarget?
    /// 顶部头像栏 = 朋友（互相关注），来自 familiar/atlist，不是粉丝
    @State private var friends: [DYFriend] = []
    @State private var counts: [Int: Int] = [:]
    @State private var recent: [DYNotice] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        let _ = DYMessageOpenProbe.built()
        NavigationStack {
            GeometryReader { safeGeometry in
                messageContent
                    .onChange(of: safeGeometry.safeAreaInsets.top, initial: true) { _, value in messageTopInset = value }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("douyin.messages.root")
                    .modifier(DYSystemTabBar(hidden: !sidebarVisible && navigation.hasDetail && !keepsSharedChatDock,
                                             owner: onClose == nil ? .messages : nil))
                    .ignoresSafeArea(.container, edges: keepsSharedChatDock ? [.top] : [.top, .bottom])
                    .navigationTitle("")
                    .navigationBarTitleDisplayMode(.inline)
                    .backgroundPreferenceValue(DYMessageRowBoundsKey.self) { bounds in
                        GeometryReader { geo in
                            if !sidebarVisible && !navigation.hasDetail, let viewport = bounds["viewport"] {
                                let visible = geo[viewport]
                                ForEach(friendConversations.filter { $0.isPinned == true }) { row in
                                    if let anchor = bounds[row.id] {
                                        let rect = geo[anchor].intersection(visible)
                                        if !rect.isNull, rect.height > 0 {
                                            theme.messages.pinnedRow
                                                .frame(width: geo.size.width, height: rect.height)
                                                .position(x: geo.size.width / 2, y: rect.midY)
                                        }
                                    }
                                }
                            }
                        }
                        .ignoresSafeArea(.container, edges: .horizontal)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                    .background {
                        GeometryReader { _ in
                            if sidebarVisible {
                                Rectangle().fill(.regularMaterial).overlay(theme.messages.sidebarTint)
                                    .frame(width: sidebarWidth)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .ignoresSafeArea(.all, edges: [.top, .bottom])
                            } else if !navigation.hasDetail {
                                theme.messages.sidebarTint.ignoresSafeArea()
                            } else {
                                // 进了分类 / 聊天也要自己铺满底色：右侧栏那一列原来没人画，靠系统给全屏页垫的底，
                                // 切后台再回来那层底会丢，露出下面的视频
                                (navigation.isChat ? Color.ddMessageChatBackground : Color.ddBackground).ignoresSafeArea()
                            }
                        }
                    }
                    .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                    .scrollEdgeEffectHidden(true, for: .all)
                    .toolbar {
                        // iOS 27.1+ 简洁/极简：返回 / 分类 / 更多 / 我的 全在自绘右侧栏（messageRail），样式和位置跟视频页右侧栏一致。
                        // 经典模式：系统竖栏本身有 我的/消息/首页 Tab，再画一根栏会叠在同一列 →
                        // 返回、分类、更多改成系统竖栏里的项，由系统跟 Tab 一起排（同视频页经典模式），「我的」用系统 Tab 那个。
                        if #available(iOS 27.1, *), isClassicChrome {
                            if navigation.hasDetail {
                                ToolbarItem(placement: .primaryAction) { detailBackButton }
                                    .axisBehavior(.verticalPreferred)
                                    .visibilityPriority(.high)
                            }
                            ToolbarItem(placement: .bottomBar) { DYVerticalBarOnly { classicCategoryCapsule } }
                                .sharedBackgroundVisibility(.hidden)
                                .axisBehavior(.verticalPreferred)
                                .visibilityPriority(.high)
                        }
                        if #unavailable(iOS 27.1) {
                            if !navigation.hasDetail && (!DDChromeMode.isClassic(chromeModeRaw) || onClose != nil) {
                                ToolbarItem(placement: .cancellationAction) { rootBackButton }
                            }
                            if navigation.hasDetail {
                                ToolbarItem(placement: .cancellationAction) { detailBackButton }
                            }
                        }
                        if navigation.isChat {
                            if #unavailable(iOS 27.1) {
                                ToolbarItem(placement: .primaryAction) { chatOptionsButton }
                            }
                        }
                    }
            }
            .ignoresSafeArea(.keyboard)   // 键盘不给这一层减高度：右侧栏是贴底排的，减高度就整列上移

        }
        .overlay {
            if openingChat == "forwarded-share", let forwardedShare {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在打开“\(forwardedShare.contact.name)”")
                }
                .padding(24).glassEffect(.regular, in: .rect(cornerRadius: 20))
            }
        }
        .alert("暂未打开会话", isPresented: $shareOpenFailed) {
            Button("重试") { shareOpenAttempt += 1 }
            Button("返回", role: .cancel) { onClose?() }
        } message: { Text("会话可能还在同步，请稍后重试。重试只打开聊天，不会再次发送。") }
        .task(id: "\(forwardedShare?.id.uuidString ?? "")-\(shareOpenAttempt)") {
            guard let forwardedShare else { return }
            let request = "\(forwardedShare.id.uuidString)-\(shareOpenAttempt)"
            guard handledShareRequest != request else { return }
            await openSharedConversation(forwardedShare)
            if !Task.isCancelled { handledShareRequest = request }
        }
        .alert("操作未完成", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("好", role: .cancel) { actionError = nil }
        } message: { Text(actionError ?? "请稍后重试") }
        .alert("删除这条会话？", isPresented: Binding(get: { deletingConversation != nil }, set: { if !$0 { deletingConversation = nil } })) {
            Button("删除", role: .destructive) {
                if let row = deletingConversation { Task { await changeConversation(row, action: .delete) } }
                deletingConversation = nil
            }
            Button("取消", role: .cancel) { deletingConversation = nil }
        } message: { Text("会话将从消息列表移除。") }
        .alert("删除这条消息？", isPresented: Binding(get: { deletingMessageToken != nil }, set: { if !$0 { deletingMessageToken = nil } })) {
            Button("删除", role: .destructive) {
                if let token = deletingMessageToken { Task { await deleteChatMessage(token) } }
                deletingMessageToken = nil
            }
            Button("取消", role: .cancel) { deletingMessageToken = nil }
        }
        .task(id: navigation.chatID) {
            guard let id = navigation.chatID else { return }
            while !Task.isCancelled, navigation.chatID == id {
                if let web = chatModel.web, let snapshot = await DYChatWebBridge.snapshot(web, headerInset: messageTopInset + 72),
                   !Task.isCancelled, snapshot.id == id, navigation.chatID == id {
                    composer.setAccountScope(cache.accountScope)
                    await composer.refresh(web: web, id: id)
                    if !DYNativeChat.enabled { await DYChatWebBridge.keepBottomAnchored(web) }
                    if var row = cache.selectedChat, row.id == id, row.streak != snapshot.streak {
                        row.streak = snapshot.streak
                        cache.selectedChat = row
                        updateConversation(row)
                    }
                }
                do { try await Task.sleep(for: .seconds(composer.isEditing ? 2 : 1)) } catch { return }
            }
        }
        .onChange(of: navigation.chatID) { _, id in
            if id == nil {
                if !nativeChat.conversationID.isEmpty { markChatRead("conversation:" + nativeChat.conversationID, fallbackLast: nil) }
                composer.disconnect(); nativeChat.close(); composerAttach?.cancel(); composerAttach = nil; composerAttachFailed = nil; composerAttachCode = nil
            }
        }
        .onAppear {
            composer.onSent = { [weak nativeChat] text in
                guard DYNativeChat.enabled, let nativeChat else { return }
                nativeChat.appendLocal(text)
                nativeChat.bumpPolling()
                Task { try? await Task.sleep(for: .milliseconds(600)); await nativeChat.refreshLatest() }
            }
            composer.onNativeStart = { [weak nativeChat] text, clientID in
                guard DYNativeChat.enabled, let nativeChat else { return }
                nativeChat.appendLocal(text, clientID: clientID)
            }
            composer.onNativeResult = { [weak nativeChat] conv, clientID, outcome in
                guard DYNativeChat.enabled, let nativeChat else { return }
                nativeChat.markLocal(clientID, conversation: conv, outcome: outcome)
                if outcome == .sent {
                    nativeChat.bumpPolling()
                    Task { try? await Task.sleep(for: .milliseconds(600)); await nativeChat.refreshLatest() }
                }
            }
            composer.detachedSend = Self.detachedChatSend
            composer.onImageSent = { [weak nativeChat] in
                guard DYNativeChat.enabled, let nativeChat else { return }
                nativeChat.bumpPolling()
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    await nativeChat.refreshLatest()
                    try? await Task.sleep(for: .seconds(2))
                    await nativeChat.refreshLatest()
                }
            }
        }
        .onChange(of: cache.accountScope) { _, scope in composer.setAccountScope(scope) }
        .onAppear {
            if let row = selectedChat { navigation.openChat(row.id, from: navigation.category) }
            else if navigation.isChat { _ = navigation.back() }
        }
        .onChange(of: cache.directRouteID) { _, id in
            if let id {
                navigation.openChat(id, from: nil)
            } else if navigation.isChat, cache.selectedChat == nil {
                _ = navigation.back()
            }
        }
        .onAppear { DYMessageOpenProbe.appeared() }
        .task { await loadRoot() }
        .task {
            // 网页聊天页 → App：点分享视频卡片跳原生播放（DouyinWebView 的 ddMsg 通道）
            if #available(iOS 27.1, *) { DYLiveModel.log("DDMSG layout=resizable") } else { DYLiveModel.log("DDMSG layout=legacy") }
            // 聊天里点对方头像/昵称：网页会整页跳 /user/<sec>（网页版主页）→ 拦下改开原生作者主页
            chatModel.onUserLink = { sec in
                Task { @MainActor in self.openUser(sec: sec) }
            }
            chatModel.onAppMessage = { json in
                guard let data = json.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
                switch obj["type"] as? String {
                case "user":
                    guard let sec = obj["sec"] as? String, !sec.isEmpty else { return }
                    DYLiveModel.log("DDMSGUSER intercept click sec=\(sec.prefix(12))")
                    Task { @MainActor in self.openUser(sec: sec) }
                case "photo":
                    // 网络原图优先；拿不到原图时网页给的是内嵌 base64 缩略图（data:），也照样能看
                    let urls = ((obj["urls"] as? [String]) ?? []).compactMap(URL.init(string:))
                        .filter { ["https", "http", "data"].contains($0.scheme ?? "") }
                    let i = (obj["index"] as? NSNumber)?.intValue ?? 0
                    let shown: [Data?] = ((obj["shown"] as? [Any]) ?? []).map { v in
                        guard let s = v as? String, let comma = s.firstIndex(of: ",") else { return nil }
                        return Data(base64Encoded: String(s[s.index(after: comma)...]), options: .ignoreUnknownCharacters)
                    }
                    DYLiveModel.log("DDPHOTO open n=\(urls.count) i=\(i) src=\(obj["src"] as? String ?? "-") shown=\(shown.compactMap { $0?.count }.map(String.init).joined(separator: ",")) sizes=\(obj["sizes"] as? String ?? "-")")
                    guard !urls.isEmpty || shown.contains(where: { $0 != nil }) else { return }
                    let pics = urls.isEmpty ? shown.map { _ in URL(string: "data:,")! } : urls
                    Task { @MainActor in self.photo = DYPhotoViewerTarget(urls: pics, start: i, fallbacks: shown) }
                case "photo-miss":
                    DYLiveModel.log("DDPHOTO miss cls=\(obj["cls"] as? String ?? "-") box=\(obj["box"] as? String ?? "-")")
                case "preview-open", "preview-close":
                    DYLiveModel.log("DDCHATPREVIEW \(obj["type"] as? String ?? "-") why=\(obj["why"] as? String ?? "-") closed=\(obj["closed"] as? Bool ?? false)")
                case "msg-menu":
                    guard let token = obj["token"] as? String, !token.isEmpty else { return }
                    Task { @MainActor in self.deletingMessageToken = token }
                case "video":
                    guard let id = obj["id"] as? String, !id.isEmpty else { return }
                    Task { @MainActor in
                        do {
                            let item = try await self.bridge.awemeDetail(id)
                            self.videoPlay = DYMessagePlay(item: item)
                            DYLiveModel.log("DDMSGVIDEO jump \(id) kind=\(item.images.isEmpty ? "video" : "gallery\(item.images.count)")")
                        } catch {
                            DYLiveModel.log("DDMSGVIDEO detail fail \(id): \(error.localizedDescription)")
                        }
                    }
                case "video-miss":
                    // 抽不到 aweme_id 时回传卡片线索（类名 / 图片数 / 链接 / payload 类型 / HTML 片段），用来迭代选择器
                    let cls = obj["classes"] as? String ?? "-"
                    let imgs = (obj["images"] as? NSNumber)?.intValue ?? -1
                    let hrefs = (obj["hrefs"] as? [String])?.joined(separator: " ") ?? "-"
                    let awe = obj["aweType"] as? String ?? "-"
                    let keys = obj["keys"] as? String ?? "-"
                    let iid = obj["itemId"] as? String ?? "-"
                    DYLiveModel.log("DDVIDEOTAP miss cls=\(cls) img=\(imgs) awe=\(awe) id=\(iid) hrefs=\(hrefs) keys=\(keys)")
                    let chain = obj["chain"] as? String ?? "-"
                    let err = obj["err"] as? String ?? "-"
                    DYLiveModel.log("DDVIDEOTAP chain=\(chain) err=\(err)")
                    DYLiveModel.log("DDVIDEOTAP html " + String((obj["html"] as? String ?? "").prefix(400)))
                case "video-probe":
                    let classes = (obj["classes"] as? [String]) ?? []
                    DYLiveModel.log("DDVIDEOPROBE " + classes.joined(separator: " | "))
                default:
                    break
                }
            }
        }
        .dyPhotoViewer($photo)
        .fullScreenCover(item: $videoPlay) { p in
            // 信息里点开的分享视频：一关掉就把它的声音彻底收掉（见 DYListPlayer.hardStopOnDismiss）
            if p.items.isEmpty {
                DYListPlayer(bridge: bridge, title: p.item.desc.isEmpty ? "视频" : p.item.desc,
                             items: [p.item], start: 0, onAuthor: { _ in }, hardStopOnDismiss: true,
                             presentsAuthor: true)
            } else {
                DYChatWorkPlayer(bridge: bridge, play: p, chat: nativeChat)
            }
        }
        .sheet(item: $chatAuthor) { author in
            NavigationStack {
                DYAuthorScreen(bridge: bridge, author: author, onWeb: onWeb)
            }
        }
        .task {
            while !Task.isCancelled {
                if !navigation.isChat && openingChat == nil && changingConversation == nil && !loadingMoreConversations {
                    await readConversations()
                    // 主列表被陌生人挤空（粉丝私信多时前几十条全归陌生人）：进页自动往下翻一次，把好友会话翻出来
                    if !autoLoadedMore, !conversations.isEmpty, friendConversations.count < 8, !conversationsExhausted {
                        autoLoadedMore = true
                        await loadMoreConversations(minNewFriends: 8)
                    }
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .onChange(of: navigation.detail) { old, current in
            // 只有真正退出分类才标已读；打开视频/作者弹层不算退出分类。
            guard old != current, case .category(let route) = old else { return }
            let seen = viewedGroups.removeValue(forKey: route) ?? []
            // 返回时角标立即清零，不等网络
            DYMessageCache.shared.clearCountsLocally(seen)
            counts = DYMessageCache.shared.snapshot.counts
            Task {
                await DYMessageCache.shared.markReadAfterExit(seen, bridge: bridge)
                counts = DYMessageCache.shared.snapshot.counts
                recent = DYMessageCache.shared.page(700)?.items ?? recent
            }
        }
        .onAppear { chatSurfaceActive = true }
        .onDisappear {
            chatSurfaceActive = false
            // 聊天网页关掉后还常驻（下次秒开）：里面正在放的视频/语音必须停，否则退出信息页还在出声
            DYChatMedia.silence(chatModel.web, reason: "messages-close")
            DYMessageCache.shared.retainChat()
        }
    }

    /// Both panes keep their identity while resizing. Explicit widths make the
    /// divider authoritative; ArrangementView treats layout ratios as preferences.
    @ContentBuilder
    private var messageContent: some View {
        if #available(iOS 27.1, *) {
            // 右侧栏跟视频页一样用 DYAdaptiveActionRail：读系统竖栏那一列的宽度，伸进去居中对齐，
            // 内容区只让出栏本身占的宽度（不再被安全区 + 栏宽挤两次）。
            // 横屏时系统竖栏会被放到左边（toolbarVerticalEdge =.leading）
            if isClassicChrome {
                messagePanes
            } else {
            DYAdaptiveActionRail { systemEdge in
                GeometryReader { safe in
                    // 全屏时一律放右边。分屏且系统竖栏在左（抖多在左半屏）时跟视频页一样进左边那一列
                    // 否则左边那一列空着成黑边、侧栏挤在中间
                    let edge: HorizontalEdge = systemEdge == .leading && (DYWindowSplit.isSplit || simpleCapsuleLeft) ? .leading : .trailing
                    // 系统竖栏和侧栏同一边时，栏居中到那一列；不同边时离边 12
                    let column = systemEdge == edge ? (edge == .leading ? safe.safeAreaInsets.leading : safe.safeAreaInsets.trailing) : 0
                    // 跟视频页同一公式：有系统竖栏时栏居中在那一列（+光学微调）；没有时离边 12
                    let outer = column > 0 ? max(0, (column - Self.railWidth) / 2 + theme.media.expandedRailOpticalInset) : 12
                    // 内容区右侧要让出：栏宽 + 栏外留白 − 系统竖栏本身（那一列内容区本来就不占）
                    let reserve = max(0, Self.railWidth + outer * 2 - column)
                    // 概念：胶囊贴边（离边 6），内容区从屏幕物理右边算，只让出胶囊 + 边距，
                    // 系统竖栏那一列也拿来用；摄像头挖孔 / 横屏刘海另算，取大的
                    let concept = conceptNav != nil && DDChromeMode.isConceptRail(chromeModeRaw) && edge == .trailing
                    let conceptReserve = conceptCapsuleLeft ? DYConceptMetrics.trailingReserve
                                                            : Self.conceptTrailingReserve(safe, column: column)
                    ZStack(alignment: edge == .leading ? .leading : .trailing) {
                        messagePanes
                            .padding(concept ? (conceptCapsuleLeft ? .leading : .trailing)
                                             : (edge == .leading ? .leading : .trailing),
                                     concept ? conceptReserve : reserve)
                            .ignoresSafeArea(.container, edges: concept ? (conceptCapsuleLeft ? .leading : .trailing) : [])
                            .opacity(showingMine ? 0 : 1)
                            .allowsHitTesting(!showingMine)
                        if showingMine || mineMounted, let mineContent {
                            // 外层整页忽略了顶部安全区；「我的」自带导航栏，内容要让开状态栏 + 导航栏，
                            // 否则页头（含「去登录」）被导航栏盖住、点不到。
                            mineContent
                                .environment(\.dyMineVisible, showingMine)
                                .environment(\.dyTrailingColumnClaimed, concept)
                                .safeAreaPadding(.top, messageTopInset)
                                // 概念：「我的」整页铺满到屏幕右边，导航胶囊直接浮在上面
                                .padding(edge == .leading ? .leading : .trailing, concept ? 0 : reserve)
                                .ignoresSafeArea(.container, edges: concept ? .trailing : [])
                                .opacity(showingMine ? 1 : 0)
                                .allowsHitTesting(showingMine)
                                .accessibilityHidden(!showingMine)
                                .onAppear { mineMounted = true }
                        }
                        messageRail
                            .padding(.horizontal, outer)
                            .frame(maxWidth: .infinity, alignment: edge == .leading ? .leading : .trailing)
                            .ignoresSafeArea(edges: .horizontal)
                    }
                }
            }
            }
        } else {
            legacyMessageContent
        }
    }

    @available(iOS 27.1, *)
    private var messagePanes: some View {
        Group {
            GeometryReader { geo in
                let split = horizontalSizeClass == .regular && DYMessageSidebarLayout.showsSplit(in: geo.size, window: chatModel.windowSize)
                let folded = isHalfFolded || DYDuoMetrics.foldIsActive(geo)
                let hinge = DYDuoMetrics.hingeSplit(geo)
                let foldCenter = hinge.flatMap { $0.book ? ($0.video.maxX + $0.panel.minX) / 2 : nil }
                    ?? (geo.size.width + geo.safeAreaInsets.trailing - geo.safeAreaInsets.leading) / 2
                let listWidth = split ? (folded ? foldCenter : DYMessageSidebarLayout.listWidth(fraction: sidebarFraction, in: geo.size.width)) : geo.size.width
                let detailWidth = split ? geo.size.width - listWidth : geo.size.width
                let rtl = layoutDirection == .rightToLeft
                let direction: CGFloat = rtl ? -1 : 1
                let routeAnimation: Animation? = split ? nil : .easeInOut(duration: reduceMotion ? 0.12 : 0.26)
                ZStack(alignment: .topLeading) {
                    root
                        .frame(width: listWidth, height: geo.size.height)
                        .clipped()
                        // 分栏时联系人和聊天之间画一条明显的竖线
                        .overlay(alignment: rtl ? .leading : .trailing) {
                            if split {
                                theme.messages.splitDivider
                                    .frame(width: theme.messages.splitDividerWidth)
                                    .ignoresSafeArea()
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.trailing, split ? detailWidth : 0)
                        .offset(x: !split && navigation.hasDetail && !reduceMotion ? -direction * geo.size.width * 0.18 : 0)
                        .opacity(!navigation.hasDetail || split ? 1 : 0)
                        .animation(routeAnimation, value: navigation.hasDetail)
                        .allowsHitTesting(!navigation.hasDetail || split)
                        .accessibilityHidden(navigation.hasDetail && !split)
                    if split && !navigation.hasDetail {
                        ContentUnavailableView("选择一条消息", systemImage: "bubble.left.and.bubble.right",
                            description: Text("在左侧选择会话，继续聊天。"))
                            .frame(width: detailWidth, height: geo.size.height)
                            .padding(.leading, listWidth)
                    }
                    detailPane
                        .frame(width: detailWidth, height: geo.size.height)
                        .clipped()
                        // Place the pane in layout coordinates. A visual offset
                        // leaves Duo's half-fold clipping on the original pane.
                        .padding(.leading, split ? listWidth : 0)
                        .offset(x: !split && !navigation.hasDetail && !reduceMotion ? direction * geo.size.width : 0)
                        .opacity(navigation.hasDetail ? 1 : 0.001)
                        .animation(routeAnimation, value: navigation.hasDetail)
                        .allowsHitTesting(navigation.hasDetail)
                        .accessibilityHidden(!navigation.hasDetail)
                    if split && !folded {
                        let dragTop = messageTopInset + 72
                        let dragHeight = max(44, geo.size.height - dragTop - 88)
                        DYMessageDivider(fraction: $sidebarFraction, width: geo.size.width)
                            .frame(height: dragHeight)
                            // Keep the hit target on the chat side so swiping a
                            // conversation works. Leave the avatar and composer
                            // clear so the transparent target never swallows taps.
                            .position(x: rtl ? detailWidth - 22 : listWidth + 22, y: dragTop + dragHeight / 2)
                    }
                }
                .clipped()
                .onChange(of: split, initial: true) { _, value in sidebarVisible = value }
                .onChange(of: listWidth, initial: true) { _, value in sidebarWidth = value }
                .onChange(of: geo.size, initial: true) { _, size in
                    messageSize = size
                }
                .onHingeChange { _, context in isHalfFolded = context.hinge?.status == .partiallyOpen }
            }
            .modifier(DYEdgeSwipeBack(action: backFromMessage))
        }
    }

    // MARK: 右侧栏（样式、宽度、底部位置照搬视频页右侧栏：54pt 玻璃胶囊、27pt 线框图标、下方小字）

    private static let railWidth: CGFloat = 54

    /// 概念模式内容区离屏幕物理右边的距离：胶囊宽 + 离边 + 8 的间隙；
    /// 硬件右侧安全区（横屏刘海）、压到右边的摄像头遮挡区比这个大就让到它们外面
    @available(iOS 27.1, *)
    private static func conceptTrailingReserve(_ geo: GeometryProxy, column: CGFloat) -> CGFloat {
        let physicalWidth = geo.size.width + column
        var r = max(DYConceptMetrics.trailingReserve, DYDuoMetrics.windowRightInset)
        for region in geo.reservedRegions(kind: .occlusion) where region.isActive {
            let f = region.frame
            // 只认挖孔大小的遮挡（状态栏那种宽条不算），且在右半边
            guard f.width > 1, f.height > 1, f.width <= 80, f.midX > physicalWidth / 2 else { continue }
            r = max(r, physicalWidth - f.minX + 4)
        }
        let v = min(r, 140)
        if v != lastConceptReserve {
            lastConceptReserve = v
            DYLiveModel.log("DDMSG concept-reserve=\(Int(v)) column=\(Int(column)) width=\(Int(physicalWidth))")
        }
        return v
    }
    @MainActor private static var lastConceptReserve: CGFloat = -1

    /// 右缘按钮列所在那一条里，系统遮挡区（状态栏时间 / 信号圈 / 摄像头）的下沿；没有就 0。
    /// 遮挡区只报一部分时，Duo 右侧有系统状态列就至少按屏高 1/4 算（时间 + 信号圈约占到那里）
    @available(iOS 27.1, *)
    private static func trailingStatusBottom(_ geo: GeometryProxy) -> CGFloat {
        let w = geo.size.width, h = geo.size.height
        let strip = CGRect(x: w - 80, y: 0, width: 80, height: h)
        var bottom: CGFloat = 0
        for region in geo.reservedRegions(kind: .occlusion) where region.isActive {
            let f = region.frame
            guard f.width > 1, f.height > 1, f.minY < h / 2, f.intersects(strip) else { continue }
            bottom = max(bottom, f.maxY)
        }
        if DYDuoMetrics.isDuoHardware, DYDuoMetrics.windowRightInset > 20 { bottom = max(bottom, h * 0.25) }
        return min(bottom, h * 0.45)
    }

    /// 取放得下的最大尺寸：整列（返回键 + 分类胶囊）顶边要落在状态列下沿 + 8 以下
    private static func conceptRailLayout(height h: CGFloat, rows: Int, hasBack: Bool,
                                          statusBottom: CGFloat, backGap: CGFloat) -> DYConceptRailLayout {
        let base = DYConceptRailLayout.forScreen(height: h, avatar: false)
        guard hasBack, statusBottom > 0 else { return base }
        let backExtra = DYConceptMetrics.width + backGap
        let limit = max(12, statusBottom + 8)
        func fits(_ l: DYConceptRailLayout) -> Bool {
            let capsule = DYConceptRailLayout.verticalPadding * 2 + l.rowHeight * CGFloat(rows) + l.spacing * CGFloat(max(0, rows - 1))
            let bottom = DYConceptMetrics.centeredRailBottom(screenHeight: h, railHeight: capsule)
            return h - bottom - capsule - backExtra >= limit
        }
        if fits(base) { return base }
        for i in 1...20 {
            let l = DYConceptRailLayout.at(CGFloat(i) / 20, avatar: false)
            if fits(l) { return l }
        }
        return DYConceptRailLayout.at(1, avatar: false)
    }

    @ViewBuilder private var messageRail: some View {
        if conceptNav != nil && DDChromeMode.isConceptRail(chromeModeRaw) {
            conceptMessageRail
        } else {
            classicMessageRail
        }
    }

    /// 概念简洁：上面一根分类胶囊（跟视频页互动胶囊同尺寸、同位置：列中心对齐屏幕中心），下面是首页导航胶囊。
    /// 信息首页不要返回（点导航胶囊的推荐就回去）；进了聊天 / 分类详情才在分类胶囊上面放一颗返回，退回信息列表
    private var conceptMessageRail: some View {
        GeometryReader { screen in
            let h = screen.size.height
            let rows = showingMine ? 0 : (navigation.isChat ? 5 : 4)
            let hasBack = !showingMine && navigation.hasDetail
            // 返回键在分类胶囊上面：整列不能伸进右侧系统状态列（时间 / 信号圈），否则返回键被盖住点不到
            let statusBottom: CGFloat = if #available(iOS 27.1, *) {
                conceptCapsuleLeft ? 0 : Self.trailingStatusBottom(screen)
            } else { 0 }
            let l = Self.conceptRailLayout(height: h, rows: rows, hasBack: hasBack, statusBottom: statusBottom,
                                           backGap: theme.media.actionGroupSpacing)
            let railHeight = DYConceptRailLayout.verticalPadding * 2 + l.rowHeight * CGFloat(rows) + l.spacing * CGFloat(max(0, rows - 1))
            ZStack(alignment: conceptCapsuleLeft ? .bottomLeading : .bottomTrailing) {
                VStack(spacing: theme.media.actionGroupSpacing) {
                    if !showingMine && navigation.hasDetail {
                        Button { backFromMessage() } label: {
                            Image(systemName: "chevron.backward")
                                .font(.title2.weight(.medium))
                                .foregroundStyle(Color.primary)
                                .frame(width: DYConceptMetrics.width, height: DYConceptMetrics.width)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .disabled(openingChat != nil)
                        .accessibilityLabel("返回")
                        .accessibilityIdentifier("douyin.messages.back")
                    }
                    // 「我的」不放分类胶囊：账号入口在名字旁的倒三角
                    if !showingMine {
                    VStack(spacing: l.spacing) {
                        do {
                            conceptCategory(.interactive, "heart", "互动",
                                            (counts[DYNoticeGroup.comment.rawValue] ?? 0) + (counts[DYNoticeGroup.digg.rawValue] ?? 0), l)
                            conceptCategory(.fans, "person", "粉丝", counts[DYNoticeGroup.fans.rawValue] ?? 0, l)
                            conceptCategory(.system, "bell", "系统", counts[DYNoticeGroup.system.rawValue] ?? 0, l)
                            conceptCategory(.stranger, "person.crop.circle.badge.questionmark", "陌生人", strangerBadge, l)
                            if navigation.isChat {
                                conceptRailItem("ellipsis", "更多", showChatOptions, 0, id: "douyin.messages.more", l) { showChatOptions = true }
                                    .popover(isPresented: $showChatOptions) {
                                        if let web = chatModel.web, let id = navigation.chatID {
                                            DYChatOptionsPopover(web: web, conversationID: id) { Task { await readConversations() } }
                                                .presentationCompactAdaptation(.popover)
                                        }
                                    }
                            }
                        }
                    }
                    .padding(.vertical, DYConceptRailLayout.verticalPadding)
                    .frame(width: DYConceptMetrics.width)
                    .ddMediaGlassCapsule()
                    .frame(width: DYRailCapsule.columnWidth)
                    }
                }
                .padding(conceptCapsuleLeft ? .leading : .trailing,
                         DYConceptMetrics.edge - (DYRailCapsule.columnWidth - DYConceptMetrics.width) / 2)
                .padding(.bottom, DYConceptMetrics.centeredRailBottom(screenHeight: h, railHeight: railHeight))
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: conceptCapsuleLeft ? .bottomLeading : .bottomTrailing)
                .themeShadow(.mediaLabel)
                if keyboardFrame == nil, let conceptNav {
                    conceptNav(showingMine, liveEntryBadge) { mine in
                        withAnimation(.easeOut(duration: 0.18)) { showingMine = mine }
                    }
                }
            }
        }
        .ignoresSafeArea()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.messages.rail")
    }

    private func conceptCategory(_ route: DYMsgRoute, _ icon: String, _ title: String, _ badge: Int, _ l: DYConceptRailLayout) -> some View {
        conceptRailItem(icon, title, navigation.category == route, badge, id: "douyin.messages.rail.\(route)", l) {
            selectCategory(route)
        }
    }

    /// 和视频页 DYConceptRailButton 同一套：实心图标、跟屏高缩放；选中用主题强调色，未读数角标
    private func conceptRailItem(_ icon: String, _ title: String, _ selected: Bool, _ badge: Int, id: String,
                                 _ l: DYConceptRailLayout, action: @escaping () -> Void) -> some View {
        let tint = selected ? theme.accent.color(for: scheme) : theme.media.onMedia.color(for: scheme)
        return Button(action: action) {
            DYConceptRailLabel(icon: icon.hasSuffix(".fill") || icon == "ellipsis" ? icon : icon + ".fill", text: title, tint: tint,
                               scale: l.glyph, number: l.number)
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text(badge > 99 ? "99+" : String(badge))
                            .font(.system(size: 9, weight: .bold)).monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4).padding(.vertical, 1.5)
                            .background(theme.status.danger.color(for: scheme), in: .capsule)
                            .offset(x: -2, y: -2)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(badge > 0 ? "\(badge) 条未读" : "")
        .accessibilityIdentifier(id)
    }

    private var classicMessageRail: some View {
        VStack(spacing: theme.media.actionGroupSpacing) {
            // 返回：单独一颗圆（跟视频页从搜索进入时的返回圆钮一致）
            if (!showingMine && navigation.hasDetail) || !DDChromeMode.isClassic(chromeModeRaw) || onClose != nil {
                Button {
                    // 信息、我的是并列两页：返回只退当前页里的上一层，到顶就关掉整页回视频（不再「我的 → 返回 → 信息」）
                    if !showingMine && navigation.hasDetail { backFromMessage() }
                    else if let onClose { onClose() } else { dismissRoot() }
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .frame(width: 50, height: 50)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(openingChat != nil)
                .accessibilityLabel("返回")
                .accessibilityIdentifier(!showingMine && navigation.hasDetail ? "douyin.messages.back" : "douyin.messages.close")
            }
            // 四个分类 + 聊天时的「更多」只属于信息页；「我的」页把这组隐藏着占位、「账号」放在同一位置，
            // 两页栏高一样，返回键不会上下跳
            if !showingMine {
                VStack(spacing: theme.media.actionItemSpacing) {
                    railItem(.interactive, icon: "heart", title: "互动",
                             badge: (counts[DYNoticeGroup.comment.rawValue] ?? 0) + (counts[DYNoticeGroup.digg.rawValue] ?? 0))
                    railItem(.fans, icon: "person", title: "粉丝", badge: counts[DYNoticeGroup.fans.rawValue] ?? 0)
                    railItem(.system, icon: "bell", title: "系统", badge: counts[DYNoticeGroup.system.rawValue] ?? 0)
                    railItem(.stranger, icon: "person.crop.circle.badge.questionmark", title: "陌生人", badge: strangerBadge)
                    if navigation.isChat { chatMoreRailButton }
                }
                .padding(.vertical, 8)
                .frame(width: Self.railWidth)
                .glassEffect(.regular, in: .capsule)
            } else {
                // 「我的」页：「账号」放在分类组的位置，整组高度跟信息页四个分类一样（空着占位），
                // 两页栏高一致，返回键不上下跳
                VStack(spacing: theme.media.actionItemSpacing) {
                    railButton(icon: "person.2.circle", title: "账号", selected: false, badge: 0,
                               id: "douyin.mine.accounts.rail") { NotificationCenter.default.post(name: .dyOpenAccounts, object: nil) }
                    .glassEffect(.regular, in: .capsule)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 8)
                .frame(width: Self.railWidth, height: 48 * 4 + theme.media.actionItemSpacing * 3 + 16)
            }
            // 我的：直接进「我的」
            if mineContent != nil || (onMine != nil && !DDChromeMode.isClassic(chromeModeRaw)) {
                VStack(spacing: theme.media.actionItemSpacing) {
                    railButton(icon: "bubble.left.and.bubble.right", title: "信息", selected: !showingMine, badge: 0,
                               dot: showingMine && unreadTotal > 0,
                               id: "douyin.messages.tab.messages") {
                        if showingMine { withAnimation(.easeOut(duration: 0.18)) { showingMine = false } }
                    }
                    railButton(icon: "person.crop.circle", title: "我的", selected: showingMine, badge: 0,
                               id: "douyin.messages.mine") {
                        if mineContent != nil {
                            if !showingMine { withAnimation(.easeOut(duration: 0.18)) { showingMine = true } }
                        } else { onMine?() }
                    }
                }
                    .padding(.vertical, 6)
                    .frame(width: Self.railWidth)
                    .glassEffect(.regular, in: .capsule)
            }
        }
        // 跟视频页右侧栏同一套避让：状态栏（时间/信号环）显示时是系统遮挡区，
        // 聊天页多一颗「更多」栏变高，返回键会顶进去被盖住。只量栏本身（不含 Spacer），
        // 被挡住就整列往下让，最多让进底部 92pt 留白；状态栏隐藏时不动。
        .modifier(DYRailReservedNudge(railEdge: (DYWindowSplit.isSplit || simpleCapsuleLeft) ? .leading : .trailing, verticalSpace: 0...92, disabled: keyboardFrame != nil))
        // 底部位置跟视频页一致：离底 92pt。
        // 键盘弹出时底部安全区（home 条那一段）消失，贴底排的栏会被顶上去一截 —— 补回来，栏就不动。
        .padding(.bottom, keyboardFrame == nil ? 92 : 92 - keyboardBottomInset)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .themeShadow(.floatingPanel)
        .ignoresSafeArea(.keyboard)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.messages.rail")
    }

    private func railItem(_ route: DYMsgRoute, icon: String, title: String, badge: Int) -> some View {
        railButton(icon: icon, title: title, selected: !showingMine && navigation.category == route, badge: badge,
                   id: "douyin.messages.rail.\(route)") {
            if showingMine { showingMine = false }
            selectCategory(route)
        }
    }

    /// 导航胶囊「信息」角标：跟首页入口同一口径（免打扰、隐藏、陌生人、我没关注的都不算），但用信息页手上最新的列表实时算，
    /// 看完消息回到列表就跟着变，不用退回视频页才刷新
    private var liveEntryBadge: Int {
        func n(_ r: DYConversationRow) -> Int { Int(r.badge) ?? (r.badge.isEmpty ? 0 : 1) }
        let notices = [DYNoticeGroup.comment, .digg, .fans, .system].reduce(0) { $0 + (counts[$1.rawValue] ?? 0) }
        let chats = conversations
            .filter { cache.hiddenConversations[$0.id] == nil && $0.muted != true && !$0.stranger && !cache.isUnfollowed($0) }
            .reduce(0) { $0 + n($1) }
        return notices + chats
    }

    /// 信息页所有未读：互动 + 粉丝 + 系统 + 陌生人 + 聊天会话
    private var unreadTotal: Int {
        let notices = [DYNoticeGroup.comment, .digg, .fans, .system].reduce(0) { $0 + (counts[$1.rawValue] ?? 0) }
        let chats = conversations.reduce(0) { $0 + (Int($1.badge) ?? ($1.badge.isEmpty ? 0 : 1)) }
        return notices + chats + strangerBadge
    }

    private func railButton(icon: String, title: String, selected: Bool, badge: Int, dot: Bool = false, id: String,
                            action: @escaping () -> Void) -> some View {
        let tint = selected ? theme.accent.color(for: scheme) : Color.primary
        return Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: selected ? icon + ".fill" : icon)
                    .font(.system(size: 23, weight: .regular, design: .rounded))
                    .foregroundStyle(tint)
                    .frame(width: 34, height: 30)
                    .overlay(alignment: .topTrailing) {
                        if badge > 0 {
                            Text(badge > 99 ? "99+" : String(badge))
                                .font(.system(size: 9, weight: .bold)).monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4).padding(.vertical, 1.5)
                                .background(theme.status.danger.color(for: scheme), in: .capsule)
                                .offset(x: 8, y: -3)
                        } else if dot {
                            Circle().fill(theme.status.danger.color(for: scheme))
                                .frame(width: 8, height: 8)
                                .offset(x: 2, y: 1)
                                .accessibilityIdentifier(id + ".dot")
                        }
                    }
                Text(title).font(.caption2.weight(.medium))
                    .foregroundStyle(selected ? tint : Color.secondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(width: Self.railWidth, height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(badge > 0 ? "\(badge) 条未读" : (dot ? "有未读" : ""))
        .accessibilityIdentifier(id)
    }

    /// iOS 27.1 以下回退：全屏覆盖（原行为）
    private var legacyMessageContent: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                root
                    .frame(width: geo.size.width, height: geo.size.height)
                    .opacity(navigation.hasDetail ? 0 : 1)
                    .allowsHitTesting(!navigation.hasDetail)
                    .accessibilityHidden(navigation.hasDetail)
                detailPane
                    .frame(width: geo.size.width, height: geo.size.height)
                    .opacity(navigation.hasDetail ? 1 : 0.001)
                    .allowsHitTesting(navigation.hasDetail)
                    .accessibilityHidden(!navigation.hasDetail)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .onChange(of: geo.size, initial: true) { _, value in
                messageSize = value
                // 记住真实尺寸：下次关闭信息页时网页按这个尺寸留在后台，回来不用整页重排
                DYChatWebSession.shared.noteMessagesSize(value)
            }
        }
        .clipped()
        .modifier(DYEdgeSwipeBack(action: backFromMessage))
    }

    private var strangerBadge: Int {
        let panel = cache.strangerUnread ?? strangerConversations.reduce(0) { $0 + (Int($1.badge) ?? 0) }
        return panel + unfollowedConversations.reduce(0) { $0 + (Int($1.badge) ?? ($1.badge.isEmpty ? 0 : 1)) }
    }
    private var friendConversations: [DYConversationRow] { conversations.filter { !$0.stranger && !cache.isUnfollowed($0) && cache.hiddenConversations[$0.id] == nil } }
    private var unfollowedConversations: [DYConversationRow] { conversations.filter { cache.isUnfollowed($0) } }
    private var strangerConversations: [DYConversationRow] { conversations.filter(\.stranger) }

    private var conversationRows: some View {
        Group {
            if conversations.isEmpty {
                Text(chatStatus).font(.footnote).foregroundStyle(.secondary).padding(20)
            }
            ForEach(friendConversations) { row in
                Button { Task { await openConversation(row) } } label: {
                    DYConversationCell(row: row, compact: compactSidebar, relation: cache.relationLabel(row), followsMe: cache.followsMe(row))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.conversation.row")
                .listRowBackground(navigation.chatID == row.id ? theme.messages.selectedRow : row.isPinned == true ? theme.messages.pinnedRow : .clear)
                .accessibilityAddTraits(navigation.chatID == row.id ? .isSelected : [])
                // 不再.disabled：点会话时整列表变「禁用」→ 所有行一起变暗，打开完再变亮。
                // 防连点由 openConversation / 改会话流程开头的 guard 负责，视觉上不动列表。
                .accessibilityValue(row.isPinned == true ? "已置顶" : "")
                .anchorPreference(key: DYMessageRowBoundsKey.self, value: .bounds) {
                    row.isPinned == true ? [row.id: $0] : [:]
                }
                // 只保留左滑：右滑会跟左缘右滑返回上一层冲突，置顶并入左滑菜单
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("删除", systemImage: "trash", role: .destructive) { deletingConversation = row }
                    Button("不显示", systemImage: "eye.slash") {
                        Task { await hideConversation(row) }
                    }
                    .tint(.gray)
                    .accessibilityHint("仅从此账号的本机列表隐藏，收到新消息时恢复，聊天记录保留")
                    Button(row.isPinned == true ? "取消置顶" : "置顶", systemImage: row.isPinned == true ? "pin.slash" : "pin.fill") {
                        Task { await changeConversation(row, action: row.isPinned == true ? .unpin : .pin) }
                    }
                    .tint(.orange)
                }
            }
            // Hidden rows still belong to the official list; keep pagination available
            // even when every loaded friend conversation is hidden locally.
            if !conversations.isEmpty, !DYNativeChat.enabled {
                Group {
                    if loadingMoreConversations {
                        HStack(spacing: 8) { ProgressView(); Text("正在加载更早的会话…") }
                    } else if conversationsExhausted {
                        Text("没有更多会话了").foregroundStyle(.secondary)
                    } else {
                        Button("加载更多会话") { Task { await loadMoreConversations(minNewFriends: 10) } }
                    }
                }
                .font(.footnote).padding(16)
                .accessibilityIdentifier("douyin.conversation.more")
            }
        }
    }

    private func hideConversation(_ row: DYConversationRow) async {
        guard changingConversation == nil, openingChat == nil else { return }
        let account = cache.accountScope
        changingConversation = row.id
        defer { changingConversation = nil }
        if navigation.chatID == row.id {
            guard !composer.working else { return }
            guard cache.accountScope == account else { return }
            openedFromShare = false
            _ = navigation.back()
            restoreConversationList()
        }
        cache.hide(row)
    }

    private func updateConversation(_ row: DYConversationRow) {
        if let index = conversations.firstIndex(where: { $0.id == row.id }) { conversations[index] = row }
        conversations.sort(by: DYConversationRow.byTimeDesc)
        cache.snapshot.conversations = conversations
        cache.save()
    }

    /// 原生气泡长按删除：只从自己这边删（同官方「删除」），服务端确认才从界面移除
    private func deleteNativeMessage(_ m: DYIMMessage) async {
        let id = nativeChat.conversationID
        guard !id.isEmpty, m.serverID > 0 else { return }
        do {
            try await DYNativeIM.shared.deleteMessage(id, serverID: m.serverID)
            nativeChat.removeLocal(m.id)
        } catch {
            DYLiveModel.log("DDNATIVECHAT delete-msg fail \(error)")
            actionError = "删除没有完成，请稍后重试"
        }
    }

    /// 删除聊天里的一条消息：交给抖音网页自己的「删除」，没确认删掉就报出来。
    private func deleteChatMessage(_ token: String) async {
        guard let web = chatModel.web else { actionError = "聊天页还没准备好"; return }
        let result = await DYChatWebBridge.deleteMessage(token: token, web: web)
        if let failure = result?.failure ?? (result == nil ? "删除没有完成，请稍后重试" : nil) { actionError = failure }
    }

    private func changeConversation(_ row: DYConversationRow, action: DYChatWebBridge.Action) async {
        guard changingConversation == nil, openingChat == nil, let web = chatModel.web else {
            DYLiveModel.log("DDCHGACT skip action=\(action.rawValue) id=\(row.id.suffix(6)) busy=\(changingConversation != nil || openingChat != nil) web=\(chatModel.web != nil)")
            return
        }
        DYLiveModel.log("DDCHGACT begin action=\(action.rawValue) id=\(row.id.suffix(6)) native=\(DYNativeChat.enabled)")
        changingConversation = row.id
        let scope = cache.accountScope
        defer { changingConversation = nil }
        do {
            // 删除会话仅在原生会话写开关打开时走原生接口，否则走官方网页菜单避免触发 imapi 写风控 KICK
            var done = false
            if action == .delete, DYNativeSwitch.conversationSetting.on, DYNativeChat.enabled, !row.stranger, row.id.hasPrefix("conversation:") {
                do {
                    try await DYNativeIM.shared.deleteConversation(String(row.id.dropFirst("conversation:".count)))
                    done = true
                } catch {
                    DYLiveModel.log("DDCHGACT native-delete fail \(error) id=\(row.id.suffix(6)) fallback=web")
                }
            }
            if action != .delete, DYNativeSwitch.conversationSetting.on, !row.stranger, row.id.hasPrefix("conversation:") {
                do {
                    try await DYNativeIM.shared.setConversationSetting(String(row.id.dropFirst("conversation:".count)), pin: action == .pin)
                    done = true
                } catch {
                    DYLiveModel.log("DDCHGACT native-pin fail \(error) id=\(row.id.suffix(6)) fallback=web")
                }
            }
            if !done { try await DYChatOpener.change(row, action: action, web: web) }
            guard cache.accountScope == scope else { return }
            DYLiveModel.log("DDCHGACT ok action=\(action.rawValue) id=\(row.id.suffix(6))")
            if action == .delete {
                cache.unhide(row.id)
                cache.markDeleted(row.id)
                conversations.removeAll { $0.id == row.id }
                cache.snapshot.conversations = conversations
                cache.save()
                if navigation.chatID == row.id { backFromMessage() }
            } else {
                var updated = row
                updated.isPinned = action == .pin
                updateConversation(updated)
                if cache.selectedChat?.id == row.id { cache.selectedChat = updated }
            }
            await readConversations()
        } catch {
            guard cache.accountScope == scope else { return }
            DYLiveModel.log("DDCHGACT fail action=\(action.rawValue) id=\(row.id.suffix(6))")
            actionError = "操作未完成，请刷新会话后重试。"
        }
    }

    private var chatOptionsButton: some View {
        Button("更多", systemImage: "ellipsis") { showChatOptions = true }
            .tint(.primary)
            .accessibilityIdentifier("douyin.messages.more")
            .popover(isPresented: $showChatOptions) {
                if let web = chatModel.web, let id = navigation.chatID {
                    DYChatOptionsPopover(web: web, conversationID: id) {
                        Task { await readConversations() }
                    }
                    .presentationCompactAdaptation(.popover)
                }
            }
            .onChange(of: showChatOptions) { _, showing in
                if !showing, let web = chatModel.web, let id = navigation.chatID {
                    Task { await DYChatWebBridge.closeOptions(web, id: id) }
                }
            }
    }

    /// 往下翻网页的私信列表，直到多读到 minNewFriends 条主列表会话（好友/群）或翻到底。
    /// 网页会话列表是虚拟列表，只渲染可视区：必须边滚边读，一次滚 0.8 屏只能读到下一屏。
    /// 粉丝私信多的账号，前面一大段全被归进「陌生人消息」，好友会话排在后面——以前按钮只滚一屏，看着像加载不出来。
    private func loadMoreConversations(minNewFriends: Int, maxSteps: Int = 60) async {
        if DYNativeChat.enabled { conversationsExhausted = true; return }
        guard !loadingMoreConversations, openingChat == nil, changingConversation == nil,
              !navigation.isChat, let web = chatModel.web else { return }
        let account = cache.accountScope
        loadingMoreConversations = true
        defer { loadingMoreConversations = false }
        let startTotal = conversations.count
        let startFriends = friendConversations.count
        var steps = 0, stalls = 0
        var bottom = false
        while steps < maxSteps, !Task.isCancelled, cache.accountScope == account, !navigation.isChat {
            steps += 1
            let r = (try? await web.callAsyncJavaScript(Self.scrollConversationsJS, arguments: [:], contentWorld: .page)) as? String ?? "none"
            try? await Task.sleep(for: .milliseconds(450))
            let before = conversations.count
            await readConversations()
            if r == "none" { break }
            if r == "bottom" {
                // 到底先等懒加载：抖音网页滚到底才去拉下一页会话
                if conversations.count == before { stalls += 1 } else { stalls = 0 }
                if stalls >= 4 { bottom = true; break }
                try? await Task.sleep(for: .milliseconds(600))
            } else { stalls = 0 }
            if friendConversations.count - startFriends >= minNewFriends { break }
        }
        conversationsExhausted = bottom
        DYLiveModel.log("DDCONVMORE steps=\(steps) total=\(startTotal)->\(conversations.count) friends=\(startFriends)->\(friendConversations.count) bottom=\(bottom)")
        // 滚回顶部：轮询只读已渲染的行，停在底部就看不到最新消息了
        _ = try? await web.callAsyncJavaScript(Self.scrollConversationsTopJS, arguments: [:], contentWorld: .page)
    }

    private func readConversations() async {
        let account = DYMessageCache.shared.accountScope
        guard !account.isEmpty else { return }
        let outcome: DYConversationSync.Outcome
        if DYNativeChat.enabled {
            // 原生：imapi 直接拉全部会话 + 头像昵称，不等私信网页、不用往下翻
            // 一次完整同步 1~2 秒（会话多时要翻 4 页），列表页 15 秒刷一次足够；新消息由聊天页自己 2~5 秒轮询
            outcome = await DYNativeConversationSync.read(account: account, bridge: bridge, minInterval: 15)
        } else {
            guard let web = chatModel.web else { return }
            // 读取与合并都交给 DYConversationSync：后台预热和消息页用的是同一套逻辑
            outcome = await DYConversationSync.read(web: web, account: account)
        }
        guard DYMessageCache.shared.accountScope == account else { return }
        if let status = outcome.status { chatStatus = status }
        if !outcome.rows.isEmpty {
            if conversations != outcome.rows { conversations = outcome.rows }
            if let selected = cache.selectedChat,
               let row = outcome.rows.first(where: { $0.id == selected.id }), row != selected {
                cache.selectedChat = row
            }
            chatStatus = ""
            let unfollowed = unfollowedConversations
            if unfollowed != cache.unfollowedRows { cache.unfollowedRows = unfollowed }
        }
    }

    #if DEBUG
    private static var debugSent = false
    #endif

    /// 聊天里点分享的视频 → 原生播放器
    private func openSharedVideo(_ id: String) {
        Task { @MainActor in
            do {
                let item = try await bridge.awemeDetail(id)
                var items = nativeChat.sharedWorkCards
                if let i = items.firstIndex(where: { $0.id == id }) {
                    items[i] = item
                    videoPlay = DYMessagePlay(item: item, items: items, start: i)
                } else {
                    videoPlay = DYMessagePlay(item: item)
                }
                DYLiveModel.log("DDMSGVIDEO jump \(id) via=native kind=\(item.images.isEmpty ? "video" : "gallery\(item.images.count)") list=\(items.count)")
            } catch {
                DYLiveModel.log("DDMSGVIDEO detail fail \(id): \(error.localizedDescription)")
                let tip = "视频暂时打不开，请稍后再试"
                videoTip = tip
                try? await Task.sleep(for: .seconds(2))
                if videoTip == tip { videoTip = nil }
            }
        }
    }

    /// 原生聊天：点下立刻进聊天、先铺本地缓存的消息再拉最新。
    /// 私信网页在后台切到这条会话（只为接上输入框发送），完全不挡界面：返回、切分类随时可点，离开就取消。
    private func openConversationNative(_ row: DYConversationRow) async {
        composerAttach?.cancel()
        cache.selectedChat = row
        chatDOMReady = true
        chatPlaceholder = nil
        navigation.openChat(row.id, from: nil)
        composerAttachFailed = nil
        composerAttachCode = nil
        composer.setAccountScope(cache.accountScope)
        if !row.stranger { composer.attachNative(id: row.id) }
        composerAttach = Task { await attachComposer(row) }
        await nativeChat.open(row.id)
        markChatRead(row.id, fallbackLast: row.lastMessageID)
    }

    /// 看过的会话：先在本机清掉未读，再请官方私信模块上报已读（失败也不影响本机显示）
    private func markChatRead(_ rowID: String, fallbackLast: String?) {
        guard DYNativeChat.enabled, rowID.hasPrefix("conversation:") else { return }
        let seen = nativeChat.conversationID == String(rowID.dropFirst("conversation:".count))
            ? nativeChat.messages.last(where: { $0.serverID > 0 })?.id : nil
        let last = [seen, fallbackLast].compactMap { $0 }.max { (UInt64($0) ?? 0) < (UInt64($1) ?? 0) }
        let rows = cache.markConversationReadLocally(rowID, lastMessageID: last)
        if conversations != rows { conversations = rows }
        if DYNativeSwitch.markRead.on {
            let convID = String(rowID.dropFirst("conversation:".count))
            let lastSeen = nativeChat.conversationID == convID ? nativeChat.messages.last(where: { $0.serverID > 0 }) : nil
            let web = chatModel.web
            Task {
                do { try await DYNativeIM.shared.markRead(convID, last: lastSeen) }
                catch {
                    DYLiveModel.log("DDNATIVECHAT mark-read native fail \(error) fallback=web")
                    if let web { await DYChatOpener.reportRead(rowID, web: web) }
                }
            }
            return
        }
        guard let web = chatModel.web else { return }
        Task { await DYChatOpener.reportRead(rowID, web: web) }
    }

    /// 主私信网页未就绪或用户已切离当前会话：复用全局唯一常驻 `/chat` WebView 单实例租约代发，
    /// 首选零网络网页内存态确认（inPageConfirmed），仅降级最多 2 次低频回查（3s 间隔），严禁 12 次高频轮询与双开 `/chat` 触发 KICK
    private static func detachedChatSend(_ convID: String, _ text: String) async -> DYChatSendOutcome {
        let c = try? await DYNativeIM.shared.conversation(convID)
        var recent: [DYIMMessage] = []
        if let c { recent = (try? await DYNativeIM.shared.recentMessages(c, limit: 30)) ?? [] }
        let baseline = DYIMMessageBaseline(serverIDs: Set(recent.map(\.serverID)),
                                           clientIDs: Set(recent.map(\.clientID).filter { !$0.isEmpty }))
        let since = UInt64(Date().timeIntervalSince1970 * 1000)
        var state: DYIMDelivery = .missing
        let (outcome, confirmed) = await DYChatWebSender.send(text, conversationID: convID) {
            if let c {
                state = await DYNativeIM.shared.deliveryState(c, clientID: "", text: text, since: since,
                                                              baseline: baseline, attempts: 2, intervalMS: 3000)
            } else {
                try? await Task.sleep(for: .seconds(2))
            }
            return state == .delivered
        }
        switch outcome {
        case .notSent: return .failed
        case .submitted: return confirmed || state == .delivered || c == nil ? .sent : .unconfirmed
        case .unconfirmed: return confirmed || state == .delivered ? .sent : .unconfirmed
        }
    }

    /// 强制重载 /chat 并以 250ms 步进探针等待 IM 水合就绪（快网 <1s 放行，上限 5s）
    private func reloadChatAndWaitReady(web: WKWebView, rowID: String) async {
        web.load(URLRequest(url: URL(string: "https://www.douyin.com/chat")!))
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline, !Task.isCancelled, navigation.chatID == rowID {
            try? await Task.sleep(for: .milliseconds(250))
            if !web.isLoading,
               let ready = (try? await web.evaluateJavaScript(
                   "(document.readyState==='complete' && (document.querySelectorAll('[data-e2e=\"conversation-item\"]').length>0 || (window.conversationStore?.conversationMap?.size||0)>0)) ? 1 : 0"
               )) as? NSNumber, ready.intValue > 0 {
                return
            }
        }
    }

    private func failAttach(_ rowID: String, code: String, forceRecover: Bool, web: WKWebView?) {
        composerAttachFailed = rowID
        composerAttachCode = code
        DYLiveModel.log("DDNATIVECHAT attach fail code=\(code) cid=\(rowID.suffix(6)) force=\(forceRecover) url=\(web?.url?.absoluteString ?? "nil")")
    }

    /// 后台把私信网页切到这条会话并接上原生输入框；主动唤醒/建连，失败自动重载自愈，手动重试强制从源站刷新
    private func attachComposer(_ row: DYConversationRow, forceRecover: Bool = false) async {
        guard !row.stranger else { return }
        composer.setAccountScope(cache.accountScope)
        if forceRecover {
            composer.resetTransientLocks()
        }
        // 主动唤醒并确保后台 /chat WebView 存在（彻底消灭重登清 chatModel.web 后 6s 死等 no-web）
        var web = DYChatWebSession.shared.ensureActiveWeb(for: chatModel)
        if web == nil {
            for _ in 0..<20 {
                guard !Task.isCancelled, navigation.chatID == row.id else { return }
                if let readyWeb = DYChatWebSession.shared.ensureActiveWeb(for: chatModel) { web = readyWeb; break }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        guard !Task.isCancelled, navigation.chatID == row.id else { return }
        guard let web else {
            failAttach(row.id, code: "E_NOWEB", forceRecover: forceRecover, web: nil)
            return
        }
        // 确保后台冻结的 requestAnimationFrame 已解冻，防止 React 编辑器迟迟不挂载
        _ = try? await web.evaluateJavaScript("if(window.__ddFrozen){window.__ddFrozen=false;document.getElementById('__dd_freeze')?.remove();const q=window.__ddRafQ||[];window.__ddRafQ=[];q.forEach(cb=>{try{window.__ddRAF(cb)}catch(e){}});} true")
        let started = Date()
        // 手动重试：强制从源站重载 /chat 吃进最新登录 Cookie 并清掉卡死浮层
        if forceRecover {
            await reloadChatAndWaitReady(web: web, rowID: row.id)
            guard !Task.isCancelled, navigation.chatID == row.id else { return }
        }
        var result = await DYChatOpener.open(row, web: web)
        if !forceRecover, (result == .notReady || result == .editorUnavailable || result == .notFound),
           !Task.isCancelled, navigation.chatID == row.id {
            let diag = (try? await web.evaluateJavaScript(#"location.pathname + ' items=' + document.querySelectorAll('[data-e2e="conversation-item"]').length + ' store=' + (window.conversationStore ? (window.conversationStore.conversationMap?.size ?? -1) : 'none') + ' ready=' + document.readyState + ' title=' + document.title.slice(0,20) + ' txt=' + JSON.stringify((document.body?.innerText || '').slice(0,60)) + ' scripts=' + document.scripts.length + ' vmok=' + !!window.__VMOK__ + ' pcim=' + Object.keys(window).some(k => k.startsWith('@pc-im')) + ' frozen=' + !!window.__ddFrozen + ' w=' + innerWidth + 'x' + innerHeight"#)) as? String ?? "-"
            let res = (try? await web.evaluateJavaScript(#"""
            JSON.stringify({
              res: performance.getEntriesByType('resource').filter(e => /pcim|vmok|imapi|im\/|social/.test(e.name)).slice(-25).map(e => {
                const u = new URL(e.name); return u.host.split('.')[0] + u.pathname.slice(-48) + ' s=' + (e.responseStatus ?? '?') + ' b=' + e.transferSize + ' ms=' + Math.round(e.duration);
              }),
              ck: document.cookie.split(';').map(c => c.split('=')[0].trim()).filter(Boolean).sort().join(','),
              err: (window.__ddErrs || []).slice(-8),
              ls: Object.keys(localStorage).filter(k => /im|chat|login|user/i.test(k)).slice(0, 20).join(',')
            })
            """#)) as? String ?? "-"
            DYLiveModel.log("DDNATIVECHAT webdiag \(res)")
            if let img = try? await web.takeSnapshot(configuration: nil), let png = img.pngData() {
                try? png.write(to: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ddchatweb.png"))
            }
            DYLiveModel.log("DDNATIVECHAT attach \(result) \(diag) → reload chat page")
            await reloadChatAndWaitReady(web: web, rowID: row.id)
            guard !Task.isCancelled, navigation.chatID == row.id else { return }
            result = await DYChatOpener.open(row, web: web)
        }
        guard !Task.isCancelled, navigation.chatID == row.id else { return }
        switch result {
        case .opened:
            for attempt in 0..<12 {
                guard !Task.isCancelled, navigation.chatID == row.id else { return }
                await composer.refresh(web: web, id: row.id)
                if composer.isConnected(to: row.id) {
                    composerAttachFailed = nil
                    composerAttachCode = nil
                    break
                }
                if attempt < 11 { try? await Task.sleep(for: .milliseconds(200)) }
            }
            #if DEBUG
            if let t = ProcessInfo.processInfo.environment["DOUDUO_CHATSEND"], !t.isEmpty, !Self.debugSent {
                Self.debugSent = true
                try? await Task.sleep(for: .seconds(2))
                composer.edit(text: t, selection: NSRange(location: (t as NSString).length, length: 0))
                try? await Task.sleep(for: .milliseconds(300))
                await composer.perform(.send)
                DYLiveModel.log("DDNATIVECHAT debug-send done err=\(composer.error ?? "-")")
            }
            #endif
            if !composer.isConnected(to: row.id) {
                failAttach(row.id, code: "E_BRIDGE", forceRecover: forceRecover, web: web)
            }
        case .notReady:
            failAttach(row.id, code: "E_NOTREADY", forceRecover: forceRecover, web: web)
        case .notFound:
            failAttach(row.id, code: "E_NOTFOUND", forceRecover: forceRecover, web: web)
        case .editorUnavailable:
            failAttach(row.id, code: "E_NOEDITOR", forceRecover: forceRecover, web: web)
        }
        DYLiveModel.log("DDNATIVECHAT attach composer=\(composer.isConnected(to: row.id)) web=\(result) ms=\(Int(Date().timeIntervalSince(started) * 1000))")
    }

    private func openConversation(_ row: DYConversationRow) async {
        if DYNativeChat.enabled, row.id.hasPrefix("conversation:") {
            guard openingChat == nil, changingConversation == nil, !composer.working else { return }
            await openConversationNative(row)
            return
        }
        guard openingChat == nil, changingConversation == nil else {
            DYLiveModel.log("DDCHAT open skip busy opening=\(openingChat ?? "-") changing=\(changingConversation ?? "-")"); return
        }
        let started = Date()
        openingChat = row.id
        defer { openingChat = nil }
        guard !composer.working else { DYLiveModel.log("DDCHAT open skip composer-working"); return }
        guard let web = chatModel.web else {
            chatStatus = "私信页面还没准备好，请稍后再试"
            DYLiveModel.log("DDCHAT open miss no-web")
            return
        }
        // 乐观跳转：点下就进聊天界面（原生表头 + 转圈），DOM 切换在后台完成。
        chatDOMReady = false
        chatPlaceholder = snapshotKey(for: row.id, web: web).flatMap { DYChatSnapshotCache.shared.image(for: $0) }
        lastOpenUsedSnapshot = chatPlaceholder != nil
        DYLiveModel.log("DDCHAT_SNAP open id=\(row.id.suffix(6)) hit=\(chatPlaceholder != nil)")
        cache.selectedChat = row
        navigation.openChat(row.id, from: nil)
        var result = await DYChatOpener.open(row, web: web)
        if case .notReady = result {
            try? await Task.sleep(for: .milliseconds(1200))
            result = await DYChatOpener.open(row, web: web)
        }
        switch result {
        case .opened:
            openedFromShare = false
            // 揭开前把所有「之后才会定」的布局一次定好（仍在黑底转圈后面做）：
            //   ① 原生输入框接管：隐藏网页输入框、定高度和底部留白（以前要等 1s 轮询才做 → 输入框跳）
            //   ② 顶部留白（原生表头高度）（以前默认 72，轮询后改成真实值 → 消息整体下移）
            //   ③ 等列表和输入框位置不再变
            let t1 = Date()
            composer.setAccountScope(cache.accountScope)
            await composer.refresh(web: web, id: row.id)
            _ = await DYChatWebBridge.snapshot(web, headerInset: messageTopInset + 72)
            let settled = await DYChatOpener.settle(web)
            guard navigation.chatID == row.id else { return }
            chatDOMReady = true
            chatPlaceholder = nil
            // 第一次进这条会话（没有快照）：停稳一会儿（等头像/图片加载）就截一张，下次进来直接有画面
            Task { [weak web] in
                try? await Task.sleep(for: .milliseconds(900))
                guard let web, navigation.chatID == row.id, chatDOMReady else { return }
                await captureChatSnapshot(row.id, web: web)
            }
            DYLiveModel.log("DDCHAT open stranger=\(row.stranger) ms=\(Int(Date().timeIntervalSince(started) * 1000)) prep_ms=\(Int(Date().timeIntervalSince(t1) * 1000)) settle=\(settled.frames)f/\(settled.ms)ms composer=\(composer.isConnected(to: row.id))")
            Task { [weak web] in
                guard let web else { return }
                let shifts = await DYChatOpener.measureShifts(web)
                DYLiveModel.log("DDCHAT_SHIFT id=\(row.id.suffix(6)) after_reveal=\(shifts)")
            }
        case .notReady, .editorUnavailable:
            chatStatus = "私信页面还没加载好，请稍后重试"
            DYLiveModel.log("DDCHAT open miss \(result)")
            rollbackOpen()
        case .notFound:
            chatStatus = "会话位置已变化，正在刷新，请再点一次"
            DYLiveModel.log("DDCHAT open miss not-found")
            rollbackOpen()
            await readConversations()
        }
    }

    /// 打开失败退回列表（乐观跳转的反向操作），别把人留在空白的聊天页
    private func rollbackOpen() {
        chatDOMReady = true
        chatPlaceholder = nil
        _ = navigation.back()
        cache.selectedChat = nil
        restoreConversationList()
    }

    private func openSharedConversation(_ receipt: DYForwardReceipt) async {
        guard openingChat == nil else { return }
        openingChat = "forwarded-share"
        defer { openingChat = nil }
        await cache.prepare()
        guard cache.accountScope == receipt.accountScope else {
            actionError = "登录账号已变化，请在消息列表中重新选择会话。"
            return
        }
        guard !composer.working else { return }
        navigation = DYMessageNavigation()
        cache.selectedChat = nil
        for _ in 0..<80 {
            guard !Task.isCancelled, cache.accountScope == receipt.accountScope else { return }
            if let web = chatModel.web, !web.isLoading {
                await DYChatOpener.restoreList(web)
                if let row = await DYChatOpener.openForwarded(receipt.contact, web: web),
                   cache.accountScope == receipt.accountScope {
                    cache.unhide(row.id)
                    cache.selectedChat = row
                    updateConversation(row)
                    openedFromShare = true
                    navigation.openChat(row.id, from: nil)
                    // 原生聊天要主动加载消息，否则分享后进来是上一次的旧内容或空白，退出重进才有
                    if DYNativeChat.enabled, row.id.hasPrefix("conversation:") {
                        Task {
                            await nativeChat.open(row.id)
                            if navigation.chatID != row.id { nativeChat.close() }
                        }
                    }
                    return
                }
                break
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        shareOpenFailed = true
    }

    private func backFromMessage() {
        DYLiveModel.log("DDCHAT back tap detail=\(navigation.hasDetail) opening=\(openingChat ?? "-") working=\(composer.working)")
        guard navigation.hasDetail, openingChat == nil else { return }
        #if DEBUG
        let started = Date()
        #endif
        Task {
            guard !composer.working else { return }
            openedFromShare = false
            let wasChat = navigation.isChat
            if navigation.back() { return }
            #if DEBUG
            DYLiveModel.log("DDCHAT_TIMING back_native_ms=\(Int(Date().timeIntervalSince(started) * 1000))")
            #endif
            guard wasChat else { return }
            restoreConversationList()
        }
    }

    private func restoreConversationList() {
        // Native cached rows are available immediately; web cleanup is serialized below.
        let leaving = chatDOMReady ? cache.selectedChat?.id : nil
        chatDOMReady = true
        chatPlaceholder = nil
        let wasStranger = cache.selectedChat?.stranger == true
        cache.selectedChat = nil
        chatModel.web?.endEditing(true)
        DYChatMedia.silence(chatModel.web, reason: "chat-back")
        Task {
            if let web = chatModel.web {
                // 网页切回列表之前，把刚看的聊天画面（含最新消息）截下来，下次进这条会话直接铺
                if let leaving { await captureChatSnapshot(leaving, web: web) }
                await DYChatOpener.restoreList(web, collapseStrangerPanel: wasStranger)
            }
            await readConversations()
        }
    }

    private func snapshotKey(for chatID: String, web: WKWebView) -> DYChatSnapshotCache.Key? {
        DYChatSnapshotCache.shared.key(scope: cache.accountScope, chatID: chatID, size: web.bounds.size, dark: scheme == .dark)
    }

    private func captureChatSnapshot(_ chatID: String, web: WKWebView) async {
        guard let key = snapshotKey(for: chatID, web: web) else { return }
        await DYChatSnapshotCache.shared.capture(web, key: key)
    }

    private func selectCategory(_ route: DYMsgRoute) {
        guard openingChat == nil, !composer.working else { return }
        openedFromShare = false
        visitedRoutes.insert(route)
        let wasChat = navigation.isChat
        navigation.select(route)
        if wasChat { restoreConversationList() }
    }

    /// Lists retain identity/scroll position, while the chat WKWebView stays mounted.
    private var detailPane: some View {
        ZStack {
            ForEach([DYMsgRoute.interactive, .fans, .system, .stranger], id: \.self) { route in
                if visitedRoutes.contains(route) {
                    let visible = !navigation.isChat && navigation.category == route
                    let active = visible
                    Group {
                        if route == .stranger {
                            DYStrangerListScreen(isActive: active, embedded: true, topInset: messageTopInset,
                                onOpen: { row in
                                    navigation.openChat(row.id, from: .stranger)
                                    if DYNativeChat.enabled, row.id.hasPrefix("conversation:") {
                                        Task {
                                            await nativeChat.open(row.id)
                                            markChatRead(row.id, fallbackLast: row.lastMessageID)
                                        }
                                    } else {
                                        cache.markConversationReadLocally(row.id, lastMessageID: row.lastMessageID)
                                    }
                                },
                                onOpeningChanged: { openingChat = $0 ? "stranger" : nil })
                        } else {
                            DYNoticeListScreen(bridge: bridge, route: route, onWeb: onWeb,
                                onViewedGroup: { group in viewedGroups[route, default: []].insert(group) },
                                isActive: active, embedded: true, topInset: messageTopInset)
                        }
                    }
                    .offset(x: !sidebarVisible && !reduceMotion && navigation.isChat && navigation.category == route
                        ? (layoutDirection == .rightToLeft ? 1 : -1) * messageSize.width * 0.18 : 0)
                    .opacity(visible ? 1 : 0)
                    .animation(sidebarVisible ? nil : .easeInOut(duration: reduceMotion ? 0.12 : 0.26), value: navigation.isChat)
                    .allowsHitTesting(active)
                    .accessibilityElement(children: .contain)
                    .accessibilityHidden(!active)
                }
            }
            chatPane
                .offset(x: !sidebarVisible && !reduceMotion && navigation.category != nil && !navigation.isChat
                    ? (layoutDirection == .rightToLeft ? -1 : 1) * messageSize.width : 0)
                .opacity(navigation.isChat ? 1 : 0.001)
                .animation(sidebarVisible ? nil : .easeInOut(duration: reduceMotion ? 0.12 : 0.26), value: navigation.isChat)
                .allowsHitTesting(navigation.isChat)
                .accessibilityHidden(!navigation.isChat)
        }
    }

    private var showsNativeChat: Bool {
        guard DYNativeChat.enabled else { return false }
        guard let row = selectedChat else { return true }
        return row.id.hasPrefix("conversation:")
    }

    private var chatPane: some View {
        ZStack(alignment: .topLeading) {
            Color.ddMessageChatBackground
            DYChatWebSurface(model: chatModel, active: chatSurfaceActive)
                .padding(.bottom, chatKeyboardOverlap)
                // 网页是 UIView，跟着键盘动画逐帧改高度会逐帧重排（输入/收起发卡）。这里直接改，不参与动画。
                .animation(nil, value: chatKeyboardOverlap)
                // 原生聊天：网页只在后台承载输入框（发送用），不显示、不接触摸
                .opacity(showsNativeChat ? 0.001 : (chatDOMReady ? 1 : 0))
                .allowsHitTesting(!showsNativeChat)
                .accessibilityHidden(showsNativeChat)
                .accessibilityIdentifier("douyin.messages.chat.detail")
                .accessibilityValue(lastOpenUsedSnapshot ? "snapshot" : "fresh")
            if showsNativeChat, navigation.isChat, let row = selectedChat {
                Color.ddMessageChatBackground
                DYNativeChatView(model: nativeChat, row: row,
                    topInset: messageTopInset + 72,
                    bottomInset: max(composerBarHeight, composer.height) + composer.bottomInset + 12 + chatKeyboardOverlap,
                    onVideo: { id in openSharedVideo(id) },
                    onPhoto: { urls, i in photo = DYPhotoViewerTarget(urls: urls, start: i) },
                    onPhotoData: { img in
                        if let d = img.jpegData(compressionQuality: 0.95) {
                            photo = DYPhotoViewerTarget(urls: [URL(string: "about:blank")!], start: 0, fallbacks: [d])
                        }
                    },
                    onProfile: row.kind == 1 && !(row.sec ?? "").isEmpty
                        ? { chatAuthor = .init(name: row.name, avatar: row.avatar, secUid: row.sec) } : nil,
                    onDelete: DYNativeSwitch.deleteMessage.on ? { m in Task { await deleteNativeMessage(m) } } : nil)
                    .task { await DYEmojiStore.shared.load(bridge: bridge) }
            }
            if !DYNativeChat.enabled, !chatDOMReady, navigation.isChat {
                // 打开会话期间：有上次的聊天画面就直接铺上（像微信，点进去立刻有内容），
                // 没有才用聊天室底色 + 转圈；都不露网页的会话列表
                ZStack(alignment: .topLeading) {
                    Color.ddMessageChatBackground
                    if let chatPlaceholder {
                        Image(uiImage: chatPlaceholder)
                            .resizable()
                            .frame(width: chatPlaceholder.size.width, height: chatPlaceholder.size.height)
                            .accessibilityIdentifier("douyin.messages.chat.snapshot")
                    } else {
                        ProgressView().tint(.primary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .transition(.opacity)
                .allowsHitTesting(true)
            }
            if navigation.isChat, let row = selectedChat {
                let author: DYAweme.Author? = row.kind == 1 && !(row.sec ?? "").isEmpty
                    ? .init(name: row.name, avatar: row.avatar, secUid: row.sec) : nil
                DYChatHeader(row: row, maximumWidth: max(160, messageSize.width - (sidebarVisible ? sidebarWidth : 0) - 24),
                    onProfile: author.map { target in { chatAuthor = target } })
                .padding(12)
                .padding(.top, messageTopInset)
            }
        }
        .overlay(alignment: .bottom) {
            if DYNativeChat.enabled, navigation.isChat, !composer.isConnected(to: navigation.chatID) {
                Group {
                    if let id = navigation.chatID, composerAttachFailed == id, let row = cache.selectedChat, row.id == id {
                        Button {
                            composerAttachFailed = nil
                            composerAttachCode = nil
                            composerAttach?.cancel()
                            composerAttach = Task { await attachComposer(row, forceRecover: true) }
                        } label: {
                            let suffix = composerAttachCode.map { " (\($0))" } ?? ""
                            Label("输入框没连上，点此重试\(suffix)", systemImage: "arrow.clockwise").font(.footnote)
                        }
                        .accessibilityIdentifier("douyin.messages.composer.retry")
                    } else {
                        HStack(spacing: 8) { ProgressView(); Text("输入框连接中…").font(.footnote).foregroundStyle(.secondary) }
                    }
                }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, composer.bottomInset + chatKeyboardOverlap)
                    .accessibilityIdentifier("douyin.messages.composer.connecting")
            }
            if composer.isConnected(to: navigation.chatID) {
                DYChatComposer(model: composer, active: navigation.isChat && openingChat == nil, bridge: bridge)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerBarHeight = $0 }
                    .padding(.horizontal, 16).padding(.bottom, composer.bottomInset + chatKeyboardOverlap)
            }
        }
        .overlay(alignment: .center) {
            if let tip = videoTip {
                Text(tip).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.7)))
                    .allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { chatPaneFrame = $0 }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { noteKeyboard($0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { noteKeyboard($0, hidden: true) }
        .accessibilityElement(children: .contain)
    }

    /// 陌生人聚合项展开后，进第一屏里第一个真实会话（没有则停在陌生人列表，也能返回）
    /// 主列表：普通会话 + 陌生人聚合项。陌生人二级面板（StrangerConversationList）里的行不算主列表
    static let conversationsJS = #"""
    (() => {
      const accountScope = window.__ddAccountScope || '';
      const inStranger = e => !!e.closest('[class*="StrangerConversationList"]');
      const badgeOf = e => {
        const b = e.querySelector('[class*="UnReadCount"].semi-badge, [class*="digitsNumber"], [class*="badge-count"]');
        if (b && b.textContent.trim()) return b.textContent.trim();
        return e.querySelector('[class*="UnReadCount"], [class*="badge-dot"]') ? '•' : '';
      };
      const convOf = e => {
        const k = Object.keys(e).find(k => k.startsWith('__reactFiber'));
        let f = k ? e[k] : null;
        for (let i = 0; f && i < 6; i++, f = f.return) if (f.memoizedProps?.conversation) return f.memoizedProps.conversation;
        return null;
      };
      const normal = [...document.querySelectorAll('[data-e2e="conversation-item"]')].filter(e => !inStranger(e));
      const box = document.querySelector('[class*="conversationStrangerBoxwrapper"]');
      const rows = normal.map((e, i) => [e, i, false]).concat(box ? [[box, 0, true]] : []);
      const extracted = rows.map(([e, idx, stranger]) => {
        const txt = s => e.querySelector(s)?.textContent?.trim() || '';
        const name = stranger
          ? (txt('[class*="StrangerBoxtitle"]') || '陌生人消息')
          : (txt('[class="conversationConversationItemtitle"]') || e.innerText.split('\n')[0].trim());
        const avatar = e.querySelector('img')?.src || null;
        const preview = txt('[class*="HinttextBox"]') || txt('[class*="StrangerBoxdesc"]') || txt('[class*="ConversationItemDescleft"]');
        const time = txt('[class*="timeStr"]') || txt('[class*="TimeStr"]');
        const c = stranger ? null : convOf(e);
        const lastMessage = c?.lastVisibleMessage || c?.lastMessage;
        const created = Number(c?.lastVisibleMessage?.createdAt || c?.lastMessage?.createdAt);
        const messageID = lastMessage?.serverId || lastMessage?.clientId || lastMessage?.id;
        const lastMessageID = messageID == null ? null : String(messageID);
        const lastMessageTime = Number.isFinite(created) && created > 0 ? (created > 1e11 ? created / 1000 : created) : null;
        const id = stranger ? 'stranger-aggregate' : typeof c?.id === 'string' && c.id ? 'conversation:' + c.id : name + '|' + (avatar || '') + '|' + stranger;
        const flame = e.querySelector('[class*="commonStreakstreakContainer"]');
        const streak = flame ? {text:flame.textContent.trim(),icon:flame.querySelector('img')?.src || null} : null;
        return { id, name, avatar, preview, time, badge: badgeOf(e), index: String(idx), stranger, streak, lastMessageTime, lastMessageID,
                 isPinned: String(e.className || '').includes('isStickOnTop'),
                 kind: c ? Number(c.type) : null, sec: c?.toParticipantSecUserId || null };
      }).filter(x => x.name);
      let state = window.__ddConversationDelta;
      if (!state || state.scope !== accountScope) state = window.__ddConversationDelta = {
        scope: accountScope, baseline: new Map(), sequence: 0, nonce: Date.now() + '-' + Math.random(), pending: null
      };
      const pending = new Map(state.baseline), changed = [];
      for (const row of extracted) {
        const fingerprint = JSON.stringify(row);
        if (state.baseline.get(row.id) !== fingerprint) changed.push(row);
        pending.set(row.id, fingerprint);
      }
      const revision = state.nonce + ':' + (++state.sequence);
      state.pending = {revision, rows: pending};
      return JSON.stringify({items: changed, revision, visible: extracted.length});
    })()
    """#

    /// 只有原生层成功合并后才推进差异基线；异常、换账号、乱序ACK不能吞掉更新。
    static let conversationsAckJS = #"""
    const state = window.__ddConversationDelta;
    if (!state?.pending || state.pending.revision !== revision) return false;
    state.baseline = state.pending.rows; state.pending = null;
    return true;
    """#

    struct ConversationDelta: Decodable {
        let items: [DYConversationRow]
        let revision: String
        let visible: Int
    }

    /// 返回 "none"（找不到列表）/ "bottom"（已到底，等懒加载）/ "moved"
    private static let scrollConversationsJS = #"""
    const root = document.querySelector('[class*="ConversationListwrapper"]');
    if (!root) return 'none';
    const list = [root, ...root.querySelectorAll('div')].find(e => e.scrollHeight > e.clientHeight + 5 && !e.closest('[class*="StrangerConversationList"]'));
    if (!list) return 'none';
    if (list.scrollTop + list.clientHeight >= list.scrollHeight - 2) {
      list.dispatchEvent(new Event('scroll', { bubbles: true }));
      return 'bottom';
    }
    list.scrollTop += Math.max(200, list.clientHeight * 0.8);
    list.dispatchEvent(new Event('scroll', { bubbles: true }));
    return 'moved';
    """#
    private static let scrollConversationsTopJS = #"""
    const root = document.querySelector('[class*="ConversationListwrapper"]');
    const list = root && [root, ...root.querySelectorAll('div')].find(e => e.scrollHeight > e.clientHeight + 5 && !e.closest('[class*="StrangerConversationList"]'));
    if (list) { list.scrollTop = 0; list.dispatchEvent(new Event('scroll', { bubbles: true })); }
    return !!list;
    """#

    private var root: some View {
        VStack(spacing: 0) {
            HStack {
                Text("消息").font(compactSidebar ? .headline : .title2.weight(.semibold))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .frame(height: theme.messages.headerHeight)
            .padding(.top, messageTopInset)
            .background(theme.messages.sidebarTint)
            .accessibilityIdentifier("douyin.messages.list.title")
            Divider()
            List {
                Group {
                    friendStrip
                    if #unavailable(iOS 27.1) { categoryStrip } else if isClassicChrome { DYHorizontalBarOnly { categoryStrip } }
                    conversationRows
                    if let error, recent.isEmpty {
                        VStack(spacing: 10) {
                            Text(error).font(.footnote).foregroundStyle(Color.primary.opacity(0.7)).multilineTextAlignment(.center)
                            Button("重试") { Task { await loadRoot() } }.buttonStyle(.bordered)
                        }
                        .padding(24)
                    }
                }
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollEdgeEffectHidden(true, for: .all)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
            .accessibilityIdentifier("douyin.messages.list")
            .transformAnchorPreference(key: DYMessageRowBoundsKey.self, value: .bounds) { bounds, viewport in
                bounds["viewport"] = viewport
            }
            .refreshable { await loadRoot() }
        }
        .background(theme.messages.sidebarTint)
        .foregroundStyle(Color.primary)
    }

    @ViewBuilder
    private var friendStrip: some View {
        if !friends.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(friends) { p in
                        Button { openFriend(p) } label: {
                            VStack(spacing: 6) {
                                CachedAsyncImage(url: p.avatar.flatMap(URL.init(string:))) { img in
                                    img.resizable().scaledToFill()
                                } placeholder: {
                                    Circle().fill(Color.primary.opacity(0.1))
                                }
                                .frame(width: 58, height: 58)
                                .clipShape(Circle())
                                .overlay(Circle().stroke(Color.primary.opacity(0.18), lineWidth: 1))
                                Text(p.name)
                                    .font(.caption)
                                    .foregroundStyle(Color.primary.opacity(0.85))
                                    .lineLimit(1)
                                    .frame(width: 64)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            // 横向 ScrollView 默认会铺进安全区（Duo 侧栏下面），裁回内容框
            .scrollClipDisabled(false)
            .clipped()
        }
    }

    private var categoryStrip: some View {
        Group {
            if compactSidebar {
                Menu {
                    Button("互动消息", systemImage: "heart") { selectCategory(.interactive) }
                    Button("粉丝消息", systemImage: "person") { selectCategory(.fans) }
                    Button("系统消息", systemImage: "bell") { selectCategory(.system) }
                    Button("陌生人消息", systemImage: "person.crop.circle.badge.questionmark") { selectCategory(.stranger) }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: "square.grid.2x2").font(.title3)
                        Text("消息分类").font(.caption2)
                    }
                    .frame(maxWidth: .infinity, minHeight: 64)
                }
                .accessibilityIdentifier("douyin.messages.categories")
            } else {
                HStack(alignment: .top, spacing: 0) {
                    category(.interactive, icon: "heart.fill", tint: .pink,
                        badge: (counts[DYNoticeGroup.comment.rawValue] ?? 0) + (counts[DYNoticeGroup.digg.rawValue] ?? 0))
                    category(.fans, icon: "person.fill", tint: .blue, badge: counts[DYNoticeGroup.fans.rawValue] ?? 0)
                    category(.system, icon: "bell.fill", tint: .gray, badge: counts[DYNoticeGroup.system.rawValue] ?? 0)
                    category(.stranger, icon: "person.crop.circle.badge.questionmark", tint: .orange, badge: strangerBadge)
                }
                .padding(.horizontal, 8).padding(.vertical, 10)
            }
        }
        .buttonStyle(.plain)
    }

    private var isClassicChrome: Bool { DDChromeMode.isClassic(chromeModeRaw) }

    /// 经典模式：系统竖栏里的分类胶囊（图标+文字，同视频页玻璃胶囊），聊天时多一个「更多」
    private var classicCategoryCapsule: some View {
        VStack(spacing: theme.media.actionItemSpacing) {
            railItem(.interactive, icon: "heart", title: "互动",
                     badge: (counts[DYNoticeGroup.comment.rawValue] ?? 0) + (counts[DYNoticeGroup.digg.rawValue] ?? 0))
            railItem(.fans, icon: "person", title: "粉丝", badge: counts[DYNoticeGroup.fans.rawValue] ?? 0)
            railItem(.system, icon: "bell", title: "系统", badge: counts[DYNoticeGroup.system.rawValue] ?? 0)
            railItem(.stranger, icon: "person.crop.circle.badge.questionmark", title: "陌生人", badge: strangerBadge)
            if navigation.isChat { chatMoreRailButton }
        }
        .padding(.vertical, 8)
        .frame(width: Self.railWidth)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.messages.rail")
    }

    private var chatMoreRailButton: some View {
        railButton(icon: "ellipsis", title: "更多", selected: showChatOptions, badge: 0,
                   id: "douyin.messages.more") { showChatOptions = true }
            .popover(isPresented: $showChatOptions) {
                if let web = chatModel.web, let id = navigation.chatID {
                    DYChatOptionsPopover(web: web, conversationID: id) {
                        Task { await readConversations() }
                    }
                    .presentationCompactAdaptation(.popover)
                }
            }
            .onChange(of: showChatOptions) { _, showing in
                if !showing, let web = chatModel.web, let id = navigation.chatID {
                    Task { await DYChatWebBridge.closeOptions(web, id: id) }
                }
            }
    }

    private var rootBackButton: some View {
        Button("返回", systemImage: "chevron.backward") { if let onClose { onClose() } else { dismissRoot() } }
            .labelStyle(.iconOnly)
            .tint(.primary)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityIdentifier("douyin.messages.close")
    }

    private var detailBackButton: some View {
        Button("返回", systemImage: "chevron.backward", action: backFromMessage)
            .labelStyle(.iconOnly)
            .tint(.primary)
            .frame(minWidth: 44, minHeight: 44)
            .disabled(openingChat != nil)
            .accessibilityIdentifier("douyin.messages.back")
    }

    private func railCategory(_ route: DYMsgRoute, icon: String, badge: Int) -> some View {
        let selected = navigation.category == route
        return Button { selectCategory(route) } label: {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(selected ? theme.accent.color(for: scheme) : Color.primary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text(badge > 99 ? "99+" : String(badge)).font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 4).padding(.vertical, 1.5)
                            .background(theme.accent.color(for: scheme), in: .capsule)
                            .offset(x: 2, y: 2)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(route == .system ? "系统消息" : route.title)
        .accessibilityValue(badge > 0 ? "\(badge) 条未读" : "")
        .accessibilityIdentifier("douyin.messages.rail.\(route)")
    }

    private func category(_ route: DYMsgRoute, icon: String, tint: Color, badge: Int) -> some View {
        Button { selectCategory(route) } label: {
            VStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 34, height: 34)
                    .background(tint, in: .circle)
                    .overlay(alignment: .topTrailing) {
                        if badge > 0 {
                            Text(badge > 99 ? "99+" : String(badge)).font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                                .padding(.horizontal, 4).padding(.vertical, 2)
                                .background(theme.accent.color(for: scheme), in: .capsule)
                                .offset(x: 8, y: -4)
                        }
                    }
                Text(route == .system ? "系统消息" : route.title).font(.caption2)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(navigation.category == route ? theme.accent.color(for: scheme) : .primary)
            }
            .frame(maxWidth: .infinity, minHeight: 58)
            .contentShape(.rect)
        }
        .accessibilityIdentifier("douyin.messages.\(route)")
        .accessibilityValue(badge > 0 ? "\(badge) 条未读" : "")
    }

    private func loadRoot() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let t0 = Date()
        let cache = DYMessageCache.shared
        await cache.prepare()
        let tPrep = Int(Date().timeIntervalSince(t0) * 1000)
        // 先还原本地数据，不清空列表、不挡着等网络；随后只合并增量。
        counts = cache.snapshot.counts
        friends = DYPeopleCache.shared.hasFriendsSnapshot ? DYPeopleCache.shared.friends : cache.snapshot.friends
        if conversations != cache.snapshot.conversations {
            conversations = cache.snapshot.conversations.sorted(by: DYConversationRow.byTimeDesc)
        }
        recent = cache.page(700)?.items ?? []
        // 进信息页的首屏成本：缓存直出花多久
        DYLiveModel.log("DDMSGROOT cached_ms=\(Int(Date().timeIntervalSince(t0) * 1000)) prepare_ms=\(tPrep) chats=\(conversations.count) recent=\(recent.count)")
        #if DEBUG
        if DYMessageFixture.enabled { return }
        #endif
        DYLiveModel.log("DDMSGCACHE restore root=\(recent.count) chats=\(conversations.count) friends=\(friends.count)")
        if let groups = try? await bridge.noticeCounts() {
            counts = cache.applyReadMask(Dictionary(groups.map { ($0.group, $0.count) }, uniquingKeysWith: { a, _ in a }))
            cache.snapshot.counts = counts
        }
        do {
            recent = try await cache.refresh(700, bridge: bridge).items
            error = nil
        } catch {
            if recent.isEmpty { self.error = error.localizedDescription }
        }
        if !DYPeopleCache.shared.hasFriendsSnapshot {
            // 朋友没有增量游标：整份只取一次并落盘，之后进消息页不再重拉。
            let fetched = (try? await bridge.followingUsers().items) ?? []
            if !fetched.isEmpty {
                DYPeopleCache.shared.mergeFriends(fetched, scope: cache.accountScope, complete: true)
                friends = DYPeopleCache.shared.friends
                cache.snapshot.friends = friends
            }
        } else if friends != DYPeopleCache.shared.friends {
            friends = DYPeopleCache.shared.friends
        }
        if friends.isEmpty {
            // familiar/atlist 有时整份空返回（换号后实测一直 0）：先用分享面板的最近联系人顶上，不落盘成朋友快照
            let fallback = DYPeopleCache.shared.contacts
                .filter { $0.kind == 1 && !($0.secUid ?? "").isEmpty }
                .prefix(20)
                .map { DYFriend(name: $0.name, avatar: $0.avatar, secUid: $0.secUid ?? "") }
            if !fallback.isEmpty { friends = Array(fallback) }
            DYLiveModel.log("DDMSGFRIENDS atlist=empty fallbackContacts=\(friends.count)")
        }
        cache.save()
    }

    /// Use the same native author screen as the recommendation feed.
    private func openFriend(_ f: DYFriend) {
        guard !f.secUid.isEmpty else { return }
        chatAuthor = .init(name: f.name, avatar: f.avatar, secUid: f.secUid)
    }

    /// 聊天网页里点了某人的头像/昵称（sec_uid）：用已知的会话/朋友资料补名字和头像，打开原生作者主页
    private func openUser(sec: String) {
        guard !sec.isEmpty, chatAuthor?.secUid != sec else { return }
        let row = (conversations + cache.strangerRows + cache.unfollowedRows).first { $0.sec == sec }
        let friend = friends.first { $0.secUid == sec }
        chatAuthor = .init(name: row?.name ?? friend?.name ?? "", avatar: row?.avatar ?? friend?.avatar, secUid: sec)
        DYLiveModel.log("DDMSGUSER open native author sec=\(sec.prefix(12)) known=\(row != nil || friend != nil)")
    }
}

// MARK: - 二级页（互动 / 粉丝 / 系统）

struct DYNoticeListScreen: View {
    let bridge: DouyinBridge
    let route: DYMsgRoute
    let onWeb: (URL) -> Void
    let onViewedGroup: (Int) -> Void
    let isActive: Bool
    let embedded: Bool
    /// 嵌在信息页右侧时外层整页忽略了顶部安全区：标题行要让开状态栏，否则「全部互动」下拉落在系统导航栏底下，点不到
    /// 。跟左侧「消息」标题同一个值，两边顶部对齐。
    var topInset: CGFloat = 0
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var emojiStore = DYEmojiStore.shared

    @State private var group: DYNoticeGroup
    @State private var items: [DYNotice] = []
    @State private var maxTime = 0
    @State private var hasMore = true
    @State private var loading = false
    @State private var error: String?
    @State private var author: DYAweme.Author?
    @State private var player: DYMessagePlay?
    @State private var opening = false
    @State private var loadGen = 0
    @State private var loadedGroup: DYNoticeGroup?
    @State private var activationGeneration = 0
    /// 长评论展开
    @State private var expanded: Set<String> = []
    @State private var truncated: Set<String> = []
    /// 直接回复评论
    @State private var replying: DYNotice?
    @State private var replyDraft = ""
    @State private var replySending = false
    @State private var replyErr: String?
    @State private var showRelogin = false
    @State private var replied: Set<String> = []
    /// 点赞名单（赞通知「等 N 人」）
    @State private var diggList: String?
    @State private var approved: Set<String> = []
    @State private var toast: String?
    @FocusState private var replyFocused: Bool
    /// 整页现在不跟键盘避让（右侧栏会错位），回复栏自己垫到键盘上方
    @State private var replyKeyboardInset: CGFloat = 0

    init(bridge: DouyinBridge, route: DYMsgRoute, onWeb: @escaping (URL) -> Void, onViewedGroup: @escaping (Int) -> Void,
         isActive: Bool = true, embedded: Bool = false, topInset: CGFloat = 0) {
        self.topInset = topInset
        self.bridge = bridge
        self.route = route
        self.onWeb = onWeb
        self.onViewedGroup = onViewedGroup
        self.isActive = isActive
        self.embedded = embedded
        let group = route.filters.first ?? .all
        _group = State(initialValue: group)
        let cached = DYMessageCache.shared.page(group.requestGroup)
        _items = State(initialValue: cached?.items ?? [])
        _maxTime = State(initialValue: cached?.maxTime ?? 0)
        _hasMore = State(initialValue: cached?.hasMore ?? true)
    }

    var body: some View {
        presentedList.frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { if opening { ProgressView().tint(.primary) } }
        .background(Color.ddBackground.ignoresSafeArea())
        .dyReloginSheet(isPresented: $showRelogin, bridge: bridge) { ok in
            replyErr = ok ? "已核验账号资料；评论权限未确认，草稿已保留，请勿连续重发" : "未完成账号核验；原登录和草稿未自动清理"
        }

        .foregroundStyle(Color.primary)
        .task(id: "\(group.rawValue):\(isActive)") {
            guard isActive else { return }
            // 进哪个分类就记下它对应的服务端分组，退出时一起标已读（评论+赞同属互动）
            (route.readGroups + group.extraReadGroups).forEach { onViewedGroup($0) }
            if loadedGroup != group {
                let requested = group
                await reload(reset: true)
                if !Task.isCancelled { loadedGroup = requested }
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_READ_AUDIT"] == "1", let values = try? await bridge.noticeCounts() {
                DYLiveModel.log("DDREADAUDIT inside-category " + values.map { "\($0.group)=\($0.count)" }.joined(separator: ","))
            }
            #endif
        }
        .task(id: isActive) { if isActive { await emojiStore.load(bridge: bridge) } }
        .onChange(of: isActive) { _, active in
            activationGeneration += 1
            if !active { replyFocused = false }
        }
        .sheet(item: $author) { a in
            NavigationStack {
                DYAuthorScreen(bridge: bridge, author: a, onWeb: onWeb)
            }
            .presentationDetents([.medium, .large])
            .presentationBackground(Color.ddBackground)
        }
        .sheet(item: Binding(get: { diggList.map { DYMoveRequest(ids: [$0]) } }, set: { diggList = $0?.ids.first })) { r in
            DYDiggUsersScreen(bridge: bridge, awemeID: r.ids[0]) { a in diggList = nil; author = a }
        }
        .fullScreenCover(item: $player) { p in
            DYListPlayer(bridge: bridge, title: p.item.desc.isEmpty ? "视频" : p.item.desc, items: [p.item], start: 0,
                         onAuthor: { author = $0.author }, commentFocus: p.focus, hardStopOnDismiss: true)
        }
        .safeAreaInset(edge: .bottom) { if replying != nil { replyBar.padding(.bottom, replyKeyboardInset) } }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            setReplyKeyboard(note, hidden: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { note in
            setReplyKeyboard(note, hidden: true)
        }
        .overlay(alignment: .bottom) {
            if let t = toast {
                Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.7)))
                    .padding(.bottom, replying == nil ? 40 : 120)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: 直接回复评论

    @ViewBuilder
    private var presentedList: some View {
        if embedded {
            VStack(spacing: 0) {
                HStack {
                    Spacer(minLength: 0)
                    if route.filters.count > 1 {
                        Menu { filterChoices } label: {
                            HStack(spacing: 6) {
                                Text(route.filterTitle(group))
                                Image(systemName: "chevron.down").font(.caption)
                            }
                            .font(.headline)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("douyin.notice.filter")
                    } else {
                        Text(route.title).font(.headline).padding(.vertical, 14)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: theme.messages.headerHeight)
                .padding(.top, topInset)
                .background(Color.ddBackground)
                Divider()
                list
            }
        } else {
            list
                .navigationTitle(route.filterTitle(group))
                .navigationBarTitleDisplayMode(.inline)
                .toolbarTitleMenu { filterChoices }
        }
    }

    private var filterChoices: some View {
        ForEach(route.filters) { g in
            Button { group = g } label: {
                if g == group { Label(route.filterTitle(g), systemImage: "checkmark") }
                else { Text(route.filterTitle(g)) }
            }
            .accessibilityIdentifier("douyin.notice.filter.\(g.rawValue)")
        }
    }

    /// 键盘在屏幕上多高，回复栏就往上垫多少（减掉窗口底部那段安全区，回复栏本来就在它上面）
    private func setReplyKeyboard(_ note: Notification, hidden: Bool) {
        var overlap: CGFloat = 0
        if !hidden, let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, frame.height > 1 {
            let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows).first { $0.isKeyWindow }
            overlap = max(0, frame.height - (window?.safeAreaInsets.bottom ?? 0))
        }
        let next = overlap > 0.5 ? overlap : 0
        guard abs(next - replyKeyboardInset) > 0.5 else { return }
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        withAnimation(.easeOut(duration: min(max(duration, 0.12), 0.35))) { replyKeyboardInset = next }
    }

    private var replyBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let n = replying {
                HStack(spacing: 6) {
                    Text("回复 @\(n.name.isEmpty ? "抖音用户" : n.name)").font(.caption).foregroundStyle(Color.primary.opacity(0.6)).lineLimit(1)
                    Spacer()
                    Button { closeReply() } label: { Image(systemName: "xmark.circle.fill").font(.caption) }
                        .buttonStyle(.plain).foregroundStyle(Color.primary.opacity(0.6))
                        .accessibilityIdentifier("douyin.notice.reply.cancel")
                }
            }
            if replyErr == DYCommentPanel.waitSignText {
                DYSignWaitHint(bridge: bridge, color: .red).accessibilityIdentifier("douyin.notice.reply.err")
                    .onReceive(bridge.$signReady) { ok in
                        guard ok else { return }
                        replyErr = DYCommentPanel.signDoneText
                        Task { @MainActor in try? await Task.sleep(for: .seconds(3)); if replyErr == DYCommentPanel.signDoneText { replyErr = nil } }
                    }
            } else if let e = replyErr {
                Text(e).font(.caption2).foregroundStyle(e == DYCommentPanel.signDoneText ? .green : .red).accessibilityIdentifier("douyin.notice.reply.err")
            }
            HStack(spacing: 8) {
                TextField("回复评论…", text: $replyDraft, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($replyFocused)
                    .onChange(of: replyFocused) { _, on in if on { DYCommentTiming.composeBegan() } }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Capsule().fill(Color.primary.opacity(0.1)))
                    .accessibilityIdentifier("douyin.notice.reply.input")
                if replyFocused {
                    Button { replyFocused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down").font(.body)
                    }
                    .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7))
                    .accessibilityLabel("收起键盘")
                }
                let empty = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button { Task { await sendReply() } } label: {
                    if replySending { ProgressView().controlSize(.small).tint(.primary) }
                    else { Image(systemName: "paperplane.fill").font(.body.weight(.semibold)) }
                }
                .buttonStyle(.plain)
                .foregroundStyle(empty ? Color.primary.opacity(0.35) : Color.primary)
                .disabled(empty || replySending)
                .accessibilityIdentifier("douyin.notice.reply.send")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.ultraThinMaterial)

    }

    private func startReply(_ n: DYNotice) {
        // 有视频和评论 id 的，一律打开那条视频的评论区并进入「回复 @它」，用评论区同一套发送。
        if n.commentFocus != nil {
            DYLiveModel.log("DDNOTICEREPLY via=comment-panel")
            Task { await open(n, reply: true) }
            return
        }
        if replying?.id != n.id { replyDraft = "" }
        replying = n; replyErr = nil
        replyFocused = true
    }

    private func closeReply() {
        replying = nil; replyDraft = ""; replyErr = nil; replyFocused = false
    }

    private func sendReply() async {
        guard let n = replying, let aweme = n.awemeID, let cid = n.cid else { return }
        let text = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !replySending else { return }
        guard bridge.signReady else {
            replyErr = DYCommentPanel.waitSignText
            DYLiveModel.log("DDSIGN reply-blocked waiting")
            Task { await bridge.prepareSigning() }
            return
        }
        replySending = true
        defer { replySending = false }
        do {
            // 一级评论：reply_id = 它；楼中楼：reply_id = 一级评论、reply_to_reply_id = 这条（网页同款）
            let thread = n.threadParent ?? cid
            let sent = try await bridge.publishComment(aweme, text: text, replyID: thread,
                                                       replyToReplyID: n.threadParent == nil ? nil : cid)
            replied.insert(n.id)
            closeReply()
            showToast("已发出，正在核对评论区…")
            // 抖音回了成功也可能看不到（挂错楼 / 被折叠）：回头真去那条评论的回复里找，找不到就照实说
            let visible = await bridge.replyIsVisible(aweme, thread: thread, id: sent.id)
            DYLiveModel.log("DDNOTICEREPLY visible=\(visible.map { $0 ? "yes" : "no" } ?? "unknown") thread=\(thread) id=\(sent.id)")
            switch visible {
            case true?: showToast("已回复，评论区可见")
            case false?:
                replied.remove(n.id)
                replyErr = "抖音收下了，但这条回复在评论区里找不到（可能被折叠或仅自己可见）。可以点视频进评论区核对。"
                replying = n
            case nil: showToast("已发出，评论区暂时核对不了")
            }
        } catch is DYLoginExpired {
            // 回复框和草稿留着：重新登录后再点一次发送
            replyErr = "抖音拦下了这次回复（需要验证或暂时受限）；登录和草稿已保留，请选择恢复方式"
            replyFocused = false
            DYRelogin.start { showRelogin = true }
        } catch let e as DYCommentUnconfirmed {
            replyErr = e.message + "，草稿已保留，勿连续重发"
        } catch {
            replyErr = "发送失败：\(error.localizedDescription)"
        }
    }

    private func showToast(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if toast == s { toast = nil } }
    }

    /// 互动「全部」走 700 分组，要剔掉关注和系统类；推荐没拿到分组号时同样借 700，只留推荐类
    private var visibleItems: [DYNotice] {
        if group.filtersLocally { return items.filter { DYNoticeKind.recommend.contains($0.type) } }
        guard route == .interactive, group == .all else { return items }
        return items.filter(DYNoticeKind.isInteractive)
    }

    @ViewBuilder
    private var list: some View {
        if let error, items.isEmpty {
            VStack(spacing: 12) {
                Text(error).font(.footnote).foregroundStyle(Color.primary.opacity(0.75)).multilineTextAlignment(.center)
                Button("重试") { Task { await reload(reset: true) } }.buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else if items.isEmpty && loading {
            ProgressView().tint(.primary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visibleItems.isEmpty && !hasMore {
            Text("暂无消息").font(.footnote).foregroundStyle(Color.primary.opacity(0.5))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visibleItems) { n in
                        VStack(alignment: .leading, spacing: 0) {
                            Button { Task { await open(n) } } label: { row(n) }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("删除这条通知", systemImage: "trash", role: .destructive) { Task { await deleteNotice(n) } }
                                        .accessibilityIdentifier("douyin.notice.delete")
                                }
                                .accessibilityIdentifier(n.isComment ? "douyin.notice.comment" : (n.awemeID == nil ? "douyin.notice.author" : "douyin.notice.video"))
                                .accessibilityValue(n.hasRead ? "已读" : "未读")
                            if n.isComment { commentActions(n) }
                            if n.isFollowRequest { followRequestActions(n) }
                            if (n.diggCount ?? 0) > 1, let aid = n.awemeID, !aid.isEmpty {
                                Button { diggList = aid } label: {
                                    Label("查看全部 \(n.diggCount ?? 0) 个赞", systemImage: "person.2")
                                        .font(.caption).padding(.leading, 54).padding(.bottom, 8)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(Color.primary.opacity(0.6))
                                .accessibilityIdentifier("douyin.notice.digglist")
                            }
                        }
                        Divider().background(Color.primary.opacity(0.08))
                    }
                    if hasMore {
                        // id 跟条数走：加载完一页后转圈仍在屏幕上也会重新触发下一页
                        ProgressView().tint(.primary).padding()
                            .id(items.count)
                            .onAppear { Task { await reload(reset: false) } }
                    }
                }
            }
            .refreshable { await reload(reset: true) }
        }
    }

    /// 互动消息里这个人和我的关系：通知自带 from_user 的 follow/follower_status；没有时退回私信查过的缓存
    private func noticeRelation(_ n: DYNotice) -> (followsMe: Bool, label: DYRelationLabel?) {
        let sec = n.author?.secUid ?? ""
        let f = n.author?.follow ?? (sec.isEmpty ? nil : DYMessageCache.shared.follow[sec])
        let fr = n.author?.follower ?? (sec.isEmpty ? nil : DYMessageCache.shared.follower[sec])
        let label = DYRelationLabel.from(follow: f, follower: fr)
        return ((fr ?? 0) > 0 || f == 2, label == .mutual ? label : nil)
    }

    private func row(_ n: DYNotice) -> some View {
        let rel = noticeRelation(n)
        return HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .topTrailing) {
                CachedAsyncImage(url: n.avatar.flatMap(URL.init(string:))) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    Color.primary.opacity(0.08)
                }
                .frame(width: 44, height: 44)
                .clipShape(Circle())
                .overlay(alignment: .bottomTrailing) { if rel.followsMe { DYFollowingHeart().offset(x: 3, y: 3) } }
                if !n.hasRead {
                    Circle().fill(Color.red).frame(width: 8, height: 8).offset(x: 2, y: -2)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(n.name.isEmpty ? "抖音用户" : n.name)
                        .font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let label = rel.label { DYRelationTag(label: label) }
                }
                if n.isComment || n.isMention {
                    Text(n.action).font(.caption).foregroundStyle(Color.primary.opacity(0.5))
                    commentText(n)
                    if let q = n.quote, !q.isEmpty {
                        HStack(spacing: 6) {
                            Rectangle().fill(Color.primary.opacity(0.25)).frame(width: 2)
                            emojiStore.rich(q).font(.caption).foregroundStyle(Color.primary.opacity(0.5)).lineLimit(2)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    emojiStore.rich(n.detail.isEmpty ? n.action : "\(n.action) · \(n.detail)")
                        .font(.footnote).foregroundStyle(Color.primary.opacity(0.75)).lineLimit(2)
                }
                // 评论配图：最多显示 3 张缩略图
                if let imgs = n.images, !imgs.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(Array(imgs.prefix(3)), id: \.self) { s in
                            CachedAsyncImage(url: URL(string: s)) { img in img.resizable().scaledToFill() } placeholder: { Color.primary.opacity(0.06) }
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    .padding(.top, 2)
                    .accessibilityIdentifier("douyin.notice.commentImages")
                }
                Text(DYFormat.time(n.time)).font(.caption2).foregroundStyle(Color.primary.opacity(0.45))
            }
            Spacer(minLength: 8)
            if let c = n.cover, let u = URL(string: c) {
                CachedAsyncImage(url: u) { img in img.resizable().scaledToFill() } placeholder: { Color.primary.opacity(0.06) }
                    .frame(width: 44, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    /// 评论正文：默认 3 行，超出才出「展开」
    private func commentText(_ n: DYNotice) -> some View {
        let open = expanded.contains(n.id)
        var detail = n.detail
        #if DEBUG
        // 验收用：把评论正文拉长，检查「展开」只在超过 3 行时出现
        if ProcessInfo.processInfo.environment["DOUDUO_LONGNOTICE"] == "1" { detail = String(repeating: detail + "。", count: 5) }
        #endif
        let text = emojiStore.rich(detail).font(.subheadline)
        return text
            .foregroundStyle(Color.primary.opacity(0.92))
            .lineLimit(open ? nil : 3)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                // 量完整高度和 3 行高度，比较是否被截断
                ZStack {
                    text.fixedSize(horizontal: false, vertical: true).hidden()
                        .background(GeometryReader { full in
                            text.lineLimit(3).fixedSize(horizontal: false, vertical: true).hidden()
                                .background(GeometryReader { cut in
                                    Color.clear.onAppear { markTruncated(n.id, full.size.height > cut.size.height + 1) }
                                        .onChange(of: full.size.height) { _, h in markTruncated(n.id, h > cut.size.height + 1) }
                                })
                        })
                }
                .hidden()
            }
    }

    private func markTruncated(_ id: String, _ isCut: Bool) {
        if isCut { if !truncated.contains(id) { truncated.insert(id) } }
        else if truncated.contains(id) { truncated.remove(id) }
    }

    /// 删除一条通知：抖音确认了才从列表和缓存里拿掉
    private func deleteNotice(_ n: DYNotice) async {
        do {
            switch try await bridge.deleteNotice(n.id) {
            case .ok:
                items.removeAll { $0.id == n.id }
                let g = group.requestGroup
                if var page = DYMessageCache.shared.page(g) { page.items.removeAll { $0.id == n.id }; DYMessageCache.shared.store(page, group: g) }
                showToast("已删除")
            case .notLoggedIn: showToast("抖音未登录")
            case .failed(let why): showToast("没删掉：" + why)
            }
        } catch { showToast("没删掉：" + error.localizedDescription) }
    }

    /// 关注请求（私密账号）：通过 / 拒绝（拒绝 = notice/del action_type 1）
    private func followRequestActions(_ n: DYNotice) -> some View {
        HStack(spacing: 12) {
            if approved.contains(n.id) {
                Text("已通过").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("通过") {
                    Task {
                        guard let uid = n.author?.uid, !uid.isEmpty else { showToast("拿不到对方 id"); return }
                        do {
                            switch try await bridge.approveFollowRequest(uid: uid) {
                            case .ok: approved.insert(n.id); showToast("已通过关注请求")
                            case .notLoggedIn: showToast("抖音未登录")
                            case .failed(let why): showToast("没通过：" + why)
                            }
                        } catch { showToast("没通过：" + error.localizedDescription) }
                    }
                }
                .buttonStyle(.borderedProminent).tint(.pink)
                .accessibilityIdentifier("douyin.notice.approve")
                Button("拒绝") {
                    Task {
                        do {
                            switch try await bridge.deleteNotice(n.id, rejectFollowRequest: true) {
                            case .ok: items.removeAll { $0.id == n.id }; showToast("已拒绝")
                            case .notLoggedIn: showToast("抖音未登录")
                            case .failed(let why): showToast("没拒绝：" + why)
                            }
                        } catch { showToast("没拒绝：" + error.localizedDescription) }
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("douyin.notice.reject")
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .padding(.leading, 54).padding(.bottom, 8)
    }

    /// 评论下方：展开/收起 + 回复
    private func commentActions(_ n: DYNotice) -> some View {
        HStack(spacing: 18) {
            if truncated.contains(n.id) {
                let open = expanded.contains(n.id)
                Button {
                    withAnimation(.snappy) { if open { expanded.remove(n.id) } else { expanded.insert(n.id) } }
                } label: {
                    Label(open ? "收起" : "展开", systemImage: open ? "chevron.up" : "chevron.down")
                        .labelStyle(.titleAndIcon)
                        .padding(.vertical, 10).padding(.trailing, 8)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("douyin.notice.expand")
            }
            Button { startReply(n) } label: {
                Label(replied.contains(n.id) ? "已回复" : "回复", systemImage: "arrowshape.turn.up.left")
                    .padding(.vertical, 10).padding(.trailing, 8)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("douyin.notice.reply")
            Spacer(minLength: 0)
        }
        .buttonStyle(.plain)
        .font(.caption.weight(.medium))
        .foregroundStyle(Color.primary.opacity(0.7))
        .padding(.leading, 70)
        .padding(.trailing, 16)
        // 按钮自己带了上下 10pt 点按区，外边距相应收一点，整行视觉间距比原来宽松但不至于空
        .padding(.top, 0)
        .padding(.bottom, 4)
    }

    private func reload(reset: Bool) async {
        guard isActive else { return }
        if !reset && (!hasMore || loading) { return }
        loadGen += 1
        let gen = loadGen
        let requestedGroup = group.requestGroup
        let cache = DYMessageCache.shared
        loading = true
        defer { if gen == loadGen { loading = false } }
        if reset {
            let cached = cache.page(requestedGroup)
            items = cached?.items ?? []
            maxTime = cached?.maxTime ?? 0
            hasMore = cached?.hasMore ?? true
            error = nil
        }
        do {
            let page: DYCachedNoticePage
            if reset {
                page = try await cache.refresh(requestedGroup, bridge: bridge)
            } else {
                // 游标落在已加载区间里时（旧缓存 / 首拉多页），整页都是重复的：继续往后翻，直到拿到新条目
                let seen = Set(items.map(\.id))
                var cursor = maxTime
                var added: [DYNotice] = []
                var more = true
                for _ in 0..<8 {
                    let next = try await bridge.notices(group: requestedGroup, maxTime: cursor)
                    added += next.items.filter { !seen.contains($0.id) && !added.map(\.id).contains($0.id) }
                    more = next.hasMore && !next.items.isEmpty && next.maxTime != cursor
                    cursor = next.maxTime
                    if !added.isEmpty || !more { break }
                }
                page = DYCachedNoticePage(items: items + added, maxTime: cursor, hasMore: more)
                cache.store(page, group: requestedGroup)
                DYLiveModel.log("DDNOTICE more group=\(requestedGroup) added=\(added.count) more=\(more)")
            }
            guard gen == loadGen, !Task.isCancelled else { return }
            items = page.items
            maxTime = page.maxTime
            hasMore = page.hasMore
            error = nil
            DYLiveModel.log("DDNOTICE group=\(requestedGroup) n=\(items.count) read=deferred-until-exit")
        } catch {
            guard gen == loadGen, !Task.isCancelled else { return }
            if items.isEmpty { self.error = error.localizedDescription }
            DYLiveModel.log("DDNOTICE error \(error.localizedDescription)")
        }
    }

    private func open(_ n: DYNotice, reply: Bool = false) async {
        guard isActive else { return }
        let generation = activationGeneration
        if n.type == 33, let a = n.author {
            author = a
            return
        }
        guard let id = n.awemeID, !id.isEmpty, id != "0" else {
            if let a = n.author { author = a }
            return
        }
        guard !opening else { return }
        opening = true
        defer { opening = false }
        do {
            let item = try await bridge.awemeDetail(id)
            guard generation == activationGeneration else { return }
            // 评论通知：进视频直接打开评论区并定位到这条评论
            var focus = n.commentFocus
            focus?.startReply = reply
            player = DYMessagePlay(item: item, focus: focus)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - 公共部件

// MARK: - 打开会话（root 与陌生人二级页共用）

/// 私信走网页：普通会话在主列表（onMouseDown 选中）；陌生人先点「陌生人消息」聚合项（React onClick）
/// 展开 StrangerConversationList 面板，面板里每个人同样是 conversation-item（onMouseDown）。
@MainActor
enum DYChatOpener {
    enum Result: Equatable { case opened, notReady, notFound, editorUnavailable }

    /// 等聊天网页「不再动」：消息列表高度、输入框位置连续 3 帧不变才算稳（最多 ~700ms）。
    /// 返回 (采样次数, 毫秒)。
    static func settle(_ web: WKWebView) async -> (frames: Int, ms: Int) {
        let js = #"""
        const t0 = performance.now();
        const sig = () => {
          const list = document.querySelector('[class*="messageMessageListlist"]');
          const input = document.querySelector('[class*="componentsRightPanelinputArea"]');
          const r = input?.getBoundingClientRect();
          return [list?.scrollHeight || 0, r ? Math.round(r.top) : -1, r ? Math.round(r.height) : -1].join('|');
        };
        let last = '', same = 0, n = 0;
        while (n < 18 && same < 3) {
          await new Promise(r => requestAnimationFrame(() => setTimeout(r, 30)));
          const s = sig(); same = (s === last) ? same + 1 : 0; last = s; n++;
        }
        // 输入框最终位置定了，再定一次消息列表底部留白，免得揭开后再跳
        const ir = document.querySelector('[class*="messageMsgInputinputRow"]')?.getBoundingClientRect();
        if (ir && ir.height > 0) document.documentElement.style.setProperty('--dd-composer-inset', (innerHeight - ir.top + 16) + 'px');
        return n + ',' + Math.round(performance.now() - t0);
        """#
        guard let r = (try? await web.callAsyncJavaScript(js, arguments: [:], contentWorld: .page)) as? String else { return (0, 0) }
        let parts = r.split(separator: ",").compactMap { Int($0) }
        return (parts.first ?? 0, parts.count > 1 ? parts[1] : 0)
    }

    /// 揭开后 1.5s 内输入框/列表还挪了几次（验证用，正常应为 0）
    static func measureShifts(_ web: WKWebView) async -> Int {
        let js = #"""
        const sig = () => {
          const list = document.querySelector('[class*="messageMessageListlist"]');
          const input = document.querySelector('[class*="componentsRightPanelinputArea"]');
          const r = input?.getBoundingClientRect();
          return [list ? Math.round(list.getBoundingClientRect().top) : -1, r ? Math.round(r.top) : -1].join('|');
        };
        let last = sig(), shifts = 0;
        for (let i = 0; i < 30; i++) {
          await new Promise(r => setTimeout(r, 50));
          const s = sig(); if (s !== last) { shifts++; last = s; }
        }
        return shifts;
        """#
        return ((try? await web.callAsyncJavaScript(js, arguments: [:], contentWorld: .page)) as? NSNumber)?.intValue ?? -1
    }

    /// Serialize DOM mutations. Foreground navigation cancels the scan before
    /// acquiring this lock; scan cleanup must finish before a new chat opens.
    private static var busy: Task<Void, Never>?
    private static func exclusive<T>(_ work: @escaping @MainActor () async -> T) async -> T {
        while let running = busy { await running.value; if busy == running { busy = nil } }
        var result: T?
        let t = Task { @MainActor in result = await work() }
        busy = t
        await withTaskCancellationHandler { await t.value } onCancel: { t.cancel() }
        if busy == t { busy = nil }
        return result!
    }
    private static weak var visibleChatWeb: WKWebView?

    static func waitFor(_ web: WKWebView, _ selector: String, timeoutMS: Int = 12000) async -> Bool {
        let probe = "document.querySelectorAll(" + jsString(selector) + ").length"
        var waited = 0
        while waited < timeoutMS, !Task.isCancelled {
            // 页面加载中查到的 0 会被误判成「没有会话」
            // evaluateJavaScript 的数字回来是 NSNumber（可能桥成 Double），统一按 NSNumber 取
            if !web.isLoading, let n = (try? await web.evaluateJavaScript(probe)) as? NSNumber, n.intValue > 0 { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            waited += 50
        }
        return false
    }

    /// 网页私信 IM 就绪：会话行已渲染，或者网页 IM 的会话仓库已有会话
    static func waitForIM(_ web: WKWebView, timeoutMS: Int = 12000) async -> Bool {
        let probe = "(document.querySelectorAll('[data-e2e=\"conversation-item\"]').length || (window.conversationStore?.conversationMap?.size || 0))"
        var waited = 0
        while waited < timeoutMS, !Task.isCancelled {
            if !web.isLoading, let n = (try? await web.evaluateJavaScript(probe)) as? NSNumber, n.intValue > 0 { return true }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
            waited += 100
        }
        return false
    }

    private static weak var scanWeb: WKWebView?
    private static var scanTask: Task<[DYConversationRow]?, Never>?
    private static var scanID: UUID?
    private static var scanScope = ""
    private static weak var cachedWeb: WKWebView?
    private static var cachedScope = ""
    private static var cachedRows: [DYConversationRow] = []
    private static var cachedAt = Date.distantPast

    /// User navigation interrupts the JS scan at its next 25 ms yield. The lock
    /// stays held until cleanup finishes, so an old scan cannot close a new chat.
    static func cancelStrangerScan() async {
        guard let task = scanTask else { return }
        task.cancel()
        if let web = scanWeb {
            _ = try? await web.evaluateJavaScript("window.__ddStrangerScan = null; true")
        }
        _ = await task.value
    }

    static func strangerRows(_ web: WKWebView) async -> [DYConversationRow]? {
        let account = DYMessageCache.shared.accountScope
        if cachedWeb === web, cachedScope == account, Date().timeIntervalSince(cachedAt) < 60 {
            #if DEBUG
            DYLiveModel.log("DDSTRANGER_TIMING cache_hit rows=\(cachedRows.count)")
            #endif
            return cachedRows
        }
        if let running = scanTask {
            if scanWeb === web, scanScope == account {
                let rows = await running.value
                guard !running.isCancelled, !Task.isCancelled, DYMessageCache.shared.accountScope == account else { return nil }
                return rows
            }
            await cancelStrangerScan()
        }
        guard visibleChatWeb !== web, !Task.isCancelled else { return nil }
        #if DEBUG
        let started = Date()
        DYLiveModel.log("DDSTRANGER_TIMING scan_start")
        #endif
        let id = UUID()
        scanID = id
        scanWeb = web
        scanScope = account
        let task = Task { @MainActor () -> [DYConversationRow]? in
            await exclusive {
                guard !Task.isCancelled, visibleChatWeb !== web else { return nil }
                return await strangerRowsUnlocked(web, token: id.uuidString)
            }
        }
        scanTask = task
        let rows = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
            Task { @MainActor in
                guard scanID == id else { return }
                await cancelStrangerScan()
            }
        }
        #if DEBUG
        DYLiveModel.log("DDSTRANGER_TIMING scan_end_ms=\(Int(Date().timeIntervalSince(started) * 1000)) rows=\(rows?.count ?? 0) cancelled=\(task.isCancelled)")
        #endif
        if scanID == id { scanID = nil; scanTask = nil; scanWeb = nil }
        guard !task.isCancelled, !Task.isCancelled, DYMessageCache.shared.accountScope == account else { return nil }
        if let rows {
            cachedWeb = web; cachedScope = account; cachedRows = rows; cachedAt = Date()
        }
        return rows
    }

    private static func scanScript(_ script: String) -> String {
        let sleep = "const sleep = ms => new Promise(r => setTimeout(r, ms));"
        let cancellable = """
        const sleep = async ms => {
          const end = Date.now() + ms;
          do {
            if (window.__ddStrangerScan !== token) throw new Error('scan cancelled');
            await new Promise(r => setTimeout(r, Math.min(25, Math.max(0, end - Date.now()))));
          } while (Date.now() < end);
          if (window.__ddStrangerScan !== token) throw new Error('scan cancelled');
        };
        """
        return "if (window.__ddStrangerScan !== token) throw new Error('scan cancelled');\n" + script.replacingOccurrences(of: sleep, with: cancellable)
    }

    private static func strangerRowsUnlocked(_ web: WKWebView, token: String) async -> [DYConversationRow]? {
        guard visibleChatWeb !== web, !Task.isCancelled else { return nil }
        _ = try? await web.callAsyncJavaScript("window.__ddStrangerScan = token;", arguments: ["token": token], contentWorld: .page)
        guard await waitFor(web, "[data-e2e=\"conversation-item\"], [class*=\"conversationStrangerBoxwrapper\"]"), !Task.isCancelled else { return nil }
        let shown: Int
        do {
            guard let value = try await web.callAsyncJavaScript(scanScript(openStrangerPanelJS), arguments: ["token": token], contentWorld: .page) as? NSNumber else { return nil }
            shown = value.intValue
        } catch {
            #if DEBUG
            let failure = error as NSError
            DYLiveModel.log("DDSTRANGER_TIMING scan_error code=\(failure.code)")
            #endif
            await collapseStranger(web)
            return nil
        }
        if shown == 0, !Task.isCancelled {
            await collapseStranger(web)
            return []
        }
        let json: String?
        if shown > 0, !Task.isCancelled {
            json = try? await web.callAsyncJavaScript(scanScript(collectStrangerJS), arguments: ["token": token], contentWorld: .page) as? String
        } else { json = nil }
        await collapseStranger(web)
        guard !Task.isCancelled, let json, let data = json.data(using: .utf8),
              let rows = try? JSONDecoder().decode([DYConversationRow].self, from: data) else { return nil }
        return rows
    }

    /// 打开一个会话：普通会话在主列表里找；陌生人在展开后的陌生人面板里找。按名字+头像精确匹配，不按位置猜。
    /// Shell classes verified from a live read-only IM layout capture. Keep all message,
    /// composer, attachment and event-handler subtrees unchanged.
    static let chatChromeCSS = #"""
    html, body { width:100%!important; min-width:0!important; height:100%!important; margin:0!important; overflow:hidden!important; background:transparent!important; }
    .dd-chat-ancestor { background:transparent!important; }
    .dd-chat-page-sibling { visibility:hidden!important; pointer-events:none!important; }
    #douyin-temp-sidebar { display:none!important; }
    :is(.chatDark,.chatLight) { position:fixed!important; inset:0!important; width:100%!important; height:100%!important; max-height:none!important; border:0!important; border-radius:0!important; background:transparent!important; }
    [class*="componentsEntrywrapper"] > .semi-resizable-resizable { display:none!important; }
    [class*="componentsEntrywrapper"] { box-sizing:border-box!important; min-width:0!important; width:100%!important; height:100%!important; max-height:none!important; margin:0!important; border:0!important; border-radius:0!important; background:transparent!important; }
    [class*="componentsRightPanelwrapper"] { box-sizing:border-box!important; width:100%!important; max-width:none!important; flex:1!important; min-width:0!important; min-height:0!important; height:100%!important; background:transparent!important; }
    [class*="RightPanelHeaderconvHeader"] { display:none!important; }
    [class*="componentsRightPanelnotHeaderArea"] { position:relative!important; flex:1!important; min-height:0!important; background:transparent!important; }
    [class*="messageMessageListwrapper"] { flex:1!important; min-height:0!important; height:100%!important; background:transparent!important; }
    [class*="messageMessageListlist"] { box-sizing:border-box!important; padding-top:var(--dd-header-inset,72px)!important; padding-bottom:var(--dd-composer-inset,100px)!important; scroll-padding-top:var(--dd-header-inset,72px); scroll-padding-bottom:var(--dd-composer-inset,100px); background:transparent!important; }
    [class*="componentsRightPanelinputArea"] { position:absolute!important; inset:auto 0 0!important; z-index:2; box-sizing:border-box!important; padding:8px 16px var(--dd-native-composer-bottom,24px)!important; background:transparent!important; border:0!important; }
    [class*="messageMsgInputcontainer"], [class*="messageMsgInputinputColumn"] { background:transparent!important; border:0!important; padding:0!important; }
    [class*="messageMsgInputinputRow"] { position:relative!important; box-sizing:border-box!important; width:100%!important; min-height:44px!important; padding:4px 12px!important; border:0!important; border-radius:999px!important; align-items:center!important; }
    html[data-dd-native-composer] [class*="messageMsgInputinputRow"] { height:var(--dd-native-composer-height,44px)!important; opacity:0!important; pointer-events:none!important; }
    [class*="messageEditorimChatEditorContainer"] { min-width:0!important; flex:1!important; background:transparent!important; }
    [class*="messageEditorinputArea"] { min-height:28px!important; max-height:160px!important; overflow-y:auto!important; background:transparent!important; border:0!important; }
    [class*="messageMsgInputinputAction"] { flex-shrink:0!important; background:transparent!important; }
    html[data-dd-row-action] [class*="ConversationItemMenuwrapper"] { visibility:hidden!important; pointer-events:none!important; }
    [class*="conversationConversationInfowrapper"] { position:absolute!important; right:0!important; width:300px!important; visibility:hidden!important; pointer-events:none!important; }
    """#

    static func change(_ row: DYConversationRow, action: DYChatWebBridge.Action, web: WKWebView) async throws {
        await cancelStrangerScan()
        let success = await exclusive {
            do { try await DYChatWebBridge.change(row, action: action, web: web); return true }
            catch { return false }
        }
        if !success { throw DYChatWebBridge.BridgeError.unavailable }
    }

    static func open(_ row: DYConversationRow, web: WKWebView) async -> Result {
        let t0 = Date()
        await cancelStrangerScan()
        let tScan = Date()
        return await exclusive {
            let tLock = Date()
            let r = await openUnlocked(row, web: web)
            let inPage = (try? await web.evaluateJavaScript("(window.__ddOpenScroll||0)+','+(window.__ddOpenJS||-1)")) as? String ?? "-"
            DYLiveModel.log("DDCHAT_STEP scan=\(Int(tScan.timeIntervalSince(t0)*1000)) lock=\(Int(tLock.timeIntervalSince(tScan)*1000)) unlocked=\(Int(Date().timeIntervalSince(tLock)*1000)) \(DYChatOpener.lastSteps) scrollPages,clickToOk=\(inPage)")
            if case .opened = r { visibleChatWeb = web }
            return r
        }
    }

    static func openForwarded(_ contact: DYForwardContact, web: WKWebView) async -> DYConversationRow? {
        await cancelStrangerScan()
        return await exclusive {
            visibleChatWeb = web
            guard await waitFor(web, "[class*=\"componentsEntrywrapper\"], [data-e2e=\"conversation-item\"]"),
                  let json = try? await web.callAsyncJavaScript(DYForwardWebModel.officialRuntimeJS + DYForwardConversation.resolveJS,
                    arguments: ["recipient": contact.id, "kind": contact.kind, "secUid": contact.secUid ?? "",
                        "name": contact.name, "avatar": contact.avatar ?? ""], contentWorld: .page) as? String,
                  let data = json.data(using: .utf8), let row = try? JSONDecoder().decode(DYConversationRow.self, from: data),
                  case .opened = await openUnlocked(row, web: web) else {
                visibleChatWeb = nil
                return nil
            }
            return row
        }
    }

    /// 经官方私信模块上报会话已读（找不到模块或会话就算了，本机已读标记照常生效）
    static func reportRead(_ rowID: String, web: WKWebView) async {
        guard rowID.hasPrefix("conversation:") else { return }
        let js = DYForwardWebModel.officialRuntimeJS + #"""
        const o = window.__ddOfficialIM?.();
        let sdk = null;
        try { sdk = o?.adapter?.newImContext?.imSdkService?.imSdkManager?.getImSdkInstance(); } catch (_) {}
        if (!sdk) return 'no-sdk';
        const c = (sdk.getConversationList({}) || []).find(x => String(x.id) === id);
        if (!c) return 'no-conversation';
        try { await sdk.markConversationRead({conversation: c, force: true}); return 'ok'; }
        catch (e) { return 'fail'; }
        """#
        let id = String(rowID.dropFirst("conversation:".count))
        let r = (try? await web.callAsyncJavaScript(js, arguments: ["id": id], contentWorld: .page)) as? String ?? "error"
        DYLiveModel.log("DDNATIVECHAT mark-read \(r)")
    }

    static var lastSteps = ""
    private static func openUnlocked(_ row: DYConversationRow, web: WKWebView) async -> Result {
        let s0 = Date()
        let scope = row.stranger ? "[class*=\"StrangerConversationList\"] " : ""
        if row.stranger {
            guard await waitFor(web, "[data-e2e=\"conversation-item\"], [class*=\"conversationStrangerBoxwrapper\"]") else { return .notReady }
            let shown = ((try? await web.callAsyncJavaScript(openStrangerPanelJS, arguments: [:], contentWorld: .page)) as? NSNumber)?.intValue ?? 0
            guard shown > 0 else { return .notFound }
        } else {
            await collapseStranger(web)
        }
        let s1 = Date()
        let ready = DYNativeChat.enabled && !row.stranger
            ? await waitForIM(web)
            : await waitFor(web, scope + "[data-e2e=\"conversation-item\"]")
        guard ready else { return .notReady }
        let s2 = Date()
        defer {
            lastSteps = "collapse=\(Int(s1.timeIntervalSince(s0)*1000)) wait=\(Int(s2.timeIntervalSince(s1)*1000)) js=\(Int(Date().timeIntervalSince(s2)*1000)) loading=\(web.isLoading)"
        }
        let script = #"""
          const inStranger = e => !!e.closest('[class*="StrangerConversationList"]');
          const titleOf = e => (e.querySelector('[class="conversationConversationItemtitle"]')?.textContent || '').trim();
          const find = () => {
            const rows = [...document.querySelectorAll('[data-e2e="conversation-item"]')].filter(e => (stranger === '1') === inStranger(e));
            if (id.startsWith('conversation:')) {
              const exact = rows.find(e => {
                let f=e[Object.keys(e).find(k=>k.startsWith('__reactFiber'))];
                for(let i=0;f && i<8;i++,f=f.return) if(f.memoizedProps?.conversation) return 'conversation:'+f.memoizedProps.conversation.id === id;
                return false;
              });
              return exact || null;
            }
            const exact = rows.filter(e => titleOf(e) === name && (!avatar || e.querySelector('img')?.src === avatar));
            if(exact.length === 1) return exact[0];
            const named=rows.filter(e=>titleOf(e) === name);
            return named.length === 1 ? named[0] : null;
          };
          let row = find();
          window.__ddOpenScroll = 0;
          // 虚拟列表：不在可视区就逐屏往下找
          if (!row) {
            const wrap = document.querySelector(stranger === '1' ? '[class*="StrangerConversationListlistWrapper"]' : '[class*="ConversationListwrapper"]');
            const sc = wrap && [wrap, ...wrap.querySelectorAll('div')].find(e => e.scrollHeight > e.clientHeight + 5);
            if (sc) {
              sc.scrollTop = 0; sc.dispatchEvent(new Event('scroll', { bubbles: true }));
              for (let i = 0; i < 40 && !row; i++) {
                await new Promise(r => setTimeout(r, 200));
                window.__ddOpenScroll++;
                row = find();
                if (row || sc.scrollTop + sc.clientHeight >= sc.scrollHeight - 2) break;
                sc.scrollTop += Math.max(200, sc.clientHeight * 0.8);
                sc.dispatchEvent(new Event('scroll', { bubbles: true }));
              }
            }
          }
          window.__ddOpenT = performance.now();
          const findEditor = () => {
            const preferred = document.querySelector('[class*="messageMsgInputinputRow"] [contenteditable]:not([contenteditable="false"])');
            if (preferred && preferred.isConnected) return preferred;
            const list = document.querySelectorAll('[contenteditable]:not([contenteditable="false"])');
            for (const el of list) {
              if (el.isConnected && el.offsetWidth > 0 && el.offsetHeight > 0) return el;
            }
            return null;
          };
          const waitEditor = async (ms) => {
            const end = Date.now() + ms;
            while (Date.now() < end) {
              if (findEditor()) return true;
              await new Promise(r => setTimeout(r, 100));
            }
            return !!findEditor();
          };
          let editorReady = false;
          if (row) {
            row.scrollIntoView?.({ block: 'nearest' });
            for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click']) {
              const Ctor = type.startsWith('pointer') && window.PointerEvent ? PointerEvent : MouseEvent;
              row.dispatchEvent(new Ctor(type, { bubbles: true, cancelable: true, view: window, buttons: 1 }));
            }
            editorReady = await waitEditor(1800);
          }
          if (!editorReady) {
            // DOM 未命中或点击未切过去：走网页 IM 会话仓库兜底（含列表翻页水合）
            const store = window.conversationStore;
            const cid = id.startsWith('conversation:') ? id.slice('conversation:'.length) : '';
            let conv = cid && store && (store.conversationMap?.get?.(cid) || store.strangerConversationMap?.get?.(cid));
            if (!conv && cid && store) {
              try { store.loadMore?.(); } catch (e) {}
              try { store.fetchConversations?.(); } catch (e) {}
              const listSc = document.querySelector('[class*="ConversationListwrapper"], [class*="StrangerConversationListlistWrapper"]');
              if (listSc) listSc.scrollTop = listSc.scrollHeight;
              for (let i = 0; i < 12 && !conv; i++) {
                await new Promise(r => setTimeout(r, 150));
                conv = store.conversationMap?.get?.(cid) || store.strangerConversationMap?.get?.(cid);
              }
            }
            if (!conv || typeof store?.setCurConversation !== 'function') return row ? 'no_editor' : 'miss';
            store.setCurConversation(conv, 'click_conversation');
            editorReady = await waitEditor(2200);
            if (!editorReady) return 'no_editor';
          }
          let style = document.getElementById('dd-chat-only');
          if (!style) { style = document.createElement('style'); style.id = 'dd-chat-only'; document.head.append(style); }
          style.textContent = appearanceCSS;
          window.__ddNativeChatID = id;
          // The website also paints backdrops outside the IM ancestor chain.
          // Hide those existing siblings so transparent input chrome exposes
          // the native glass rather than the site's full-width page canvas.
          for (let e=document.querySelector('[class*="componentsEntrywrapper"]');e?.parentElement;e=e.parentElement) {
            e.parentElement.classList.add('dd-chat-ancestor');
            for (const sibling of e.parentElement.children) {
              if (sibling !== e && !['HEAD','STYLE','SCRIPT','LINK','META'].includes(sibling.tagName)) sibling.classList.add('dd-chat-page-sibling');
            }
          }
          window.__wuweiMinWidth = 320;
          window.__wuweiFixViewport?.();
          window.dispatchEvent(new Event('resize'));
          window.__ddOpenJS = Math.round(performance.now() - (window.__ddOpenT || performance.now()));
          return 'ok';
        """#
        let r = try? await web.callAsyncJavaScript(script, arguments: ["id": row.id, "name": row.name, "avatar": row.avatar ?? "", "stranger": row.stranger ? "1" : "0", "appearanceCSS": chatChromeCSS], contentWorld: .page)
        if (r as? String) == "ok" { return .opened }
        if (r as? String) == "no_editor" {
            DYLiveModel.log("DDCHAT opener no_editor stranger=\(row.stranger)")
            return .editorUnavailable
        }
        DYLiveModel.log("DDCHAT opener miss stranger=\(row.stranger)")
        return .notFound
    }

    static func restoreList(_ web: WKWebView, collapseStrangerPanel: Bool = false) async {
        await cancelStrangerScan()
        await exclusive {
        visibleChatWeb = nil
        _ = try? await web.evaluateJavaScript("document.getElementById('dd-chat-only')?.remove(); document.querySelectorAll('.dd-chat-ancestor').forEach(e=>e.classList.remove('dd-chat-ancestor')); document.querySelectorAll('.dd-chat-page-sibling').forEach(e=>e.classList.remove('dd-chat-page-sibling')); window.__ddNativeChatID=null; delete document.documentElement.dataset.ddNativeComposer; document.querySelectorAll('[class*=messageMsgInputinputRow]').forEach(e=>e.removeAttribute('aria-hidden')); document.querySelectorAll('[class*=messageMsgInputinputRow] [contenteditable]').forEach(e=>e.removeAttribute('inputmode')); true")
        if collapseStrangerPanel { await collapseStranger(web) }
        }
    }

    private static func jsString(_ s: String) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        return String(String(data: d, encoding: .utf8)!.dropFirst().dropLast())
    }

    /// 收起陌生人面板（面板头部「‹ 陌生人消息」挂的 React onClick），回到主会话列表
    static let collapseStrangerJS = #"""
    (() => {
      const h = document.querySelector('[class*="StrangerConversationListhead"]');
      if (!h) return 'closed';
      const k = Object.keys(h).find(k => k.startsWith('__reactProps'));
      if (k && h[k].onClick) { h[k].onClick({ stopPropagation(){}, preventDefault(){}, currentTarget: h, target: h }); return 'react'; }
      h.click(); return 'click';
    })()
    """#

    /// 主列表里已经有普通会话行（不在陌生人面板里）就不用收起面板，直接点
    static let mainListReadyJS = #"""
    (() => [...document.querySelectorAll('[data-e2e="conversation-item"]')]
      .some(e => !e.closest('[class*="StrangerConversationList"]')))()
    """#

    static func collapseStranger(_ web: WKWebView) async {
        // 实测：陌生人面板的表头一直在，收起后也不消失
        // 原来每次进聊天都要等满 20×25ms 才放弃 → 每次多卡 ~600ms。
        // 主列表行在就直接跳过；需要收起时最多等 150ms。
        if (try? await web.evaluateJavaScript(mainListReadyJS)) as? Bool == true { return }
        guard let result = try? await web.evaluateJavaScript(collapseStrangerJS) as? String,
              result != "closed" else { return }
        for _ in 0..<6 {
            if (try? await web.evaluateJavaScript(mainListReadyJS)) as? Bool == true { return }
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
        }
    }

    /// 主列表是虚拟列表，「陌生人消息」聚合项可能不在可视区：先从顶部逐屏找到它，再调 React onClick 展开。
    /// 展开后等行数稳定（隐藏的网页渲染慢，首屏常常只有 1 行）。返回 true = 面板已展开且有行。
    static let openStrangerPanelJS = #"""
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const rowSel = '[class*="StrangerConversationList"] [data-e2e="conversation-item"]';
    if (!document.querySelector(rowSel)) {
      const findBox = () => document.querySelector('[class*="conversationStrangerBoxwrapper"]');
      let box = findBox();
      if (!box) {
        const wrap = document.querySelector('[class*="ConversationListwrapper"]');
        const sc = wrap && [wrap, ...wrap.querySelectorAll('div')].find(e => e.scrollHeight > e.clientHeight + 5);
        if (sc) {
          sc.scrollTop = 0; sc.dispatchEvent(new Event('scroll', { bubbles: true })); await sleep(250);
          for (let i = 0; i < 40 && !(box = findBox()); i++) {
            if (sc.scrollTop + sc.clientHeight >= sc.scrollHeight - 2) break;
            sc.scrollTop += Math.max(200, sc.clientHeight * 0.8);
            sc.dispatchEvent(new Event('scroll', { bubbles: true })); await sleep(250);
          }
        }
      }
      if (!box) return false;
      const k = Object.keys(box).find(k => k.startsWith('__reactProps'));
      if (k && box[k].onClick) box[k].onClick({ stopPropagation(){}, preventDefault(){}, currentTarget: box, target: box }); else box.click();
    }
    // Opening a chat only needs the first mounted row; full collection owns pagination.
    for (let waited = 0; waited < 12000; waited += 50) {
      const n = document.querySelectorAll(rowSel).length;
      if (n > 0) return n;
      await sleep(50);
    }
    return 0;
    """#

    /// 逐屏滚动虚拟列表采集全部陌生人会话（callAsyncJavaScript 函数体，可 await）
    private static let collectStrangerJS = #"""
    const sel = '[class*="StrangerConversationList"] [data-e2e="conversation-item"]';
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    // A cold panel may initially mount only one row. Stabilization belongs to
    // this cancellable background collection, never the foreground chat opener.
    if (document.querySelectorAll(sel).length <= 1) {
      for (let waited = 0; waited < 4000; waited += 100) {
        await sleep(100);
        if (document.querySelectorAll(sel).length > 1) break;
      }
    }
    const wrap = document.querySelector('[class*="StrangerConversationListlistWrapper"]');
    const sc = wrap && [wrap, ...wrap.querySelectorAll('div')].find(e => e.scrollHeight > e.clientHeight + 5);
    const seen = new Map();
    let order = 0;
    const grab = () => document.querySelectorAll(sel).forEach(e => {
      const txt = s => e.querySelector(s)?.textContent?.trim() || '';
      const name = txt('[class="conversationConversationItemtitle"]');
      if (!name) return;
      const avatar = e.querySelector('img')?.src || null;
      const id = 's|' + name + '|' + (avatar || '');
      if (seen.has(id)) return;
      // 对方 sec_uid（React 会话对象上），用来查「关注了你 / 互相关注」
      const fk = Object.keys(e).find(k => k.startsWith('__reactFiber'));
      let f = fk ? e[fk] : null, conv = null;
      for (let i = 0; f && i < 6; i++, f = f.return) if (f.memoizedProps?.conversation) { conv = f.memoizedProps.conversation; break; }
      const sec = conv?.toParticipantSecUserId || null;
      const b = e.querySelector('[class*="UnReadCount"].semi-badge, [class*="digitsNumber"]');
      const badge = b && b.textContent.trim() ? b.textContent.trim() : (e.querySelector('[class*="UnReadCount"]') ? '•' : '');
      const y = e.getBoundingClientRect().top + (sc ? sc.scrollTop : 0);
      seen.set(id, { id, name, avatar, preview: txt('[class*="HinttextBox"]'), time: txt('[class*="timeStr"]'), observedAt: Date.now()/1000, badge, index: '0', stranger: true, kind: sec ? 1 : null, sec, _y: y, _o: order++ });
    });
    grab();
    if (sc) {
      sc.scrollTop = 0; sc.dispatchEvent(new Event('scroll', { bubbles: true })); await sleep(250); grab();
      for (let i = 0; i < 80; i++) {
        if (sc.scrollTop + sc.clientHeight >= sc.scrollHeight - 2) {
          // 到底了：等网页懒加载下一页，高度不再增长才算真到底
          const h = sc.scrollHeight; let grew = false;
          for (let w = 0; w < 4; w++) { await sleep(400); if (sc.scrollHeight > h) { grew = true; break; } }
          if (!grew) break;
        }
        sc.scrollTop += Math.max(200, sc.clientHeight * 0.8);
        sc.dispatchEvent(new Event('scroll', { bubbles: true }));
        await sleep(250); grab();
      }
      sc.scrollTop = 0; sc.dispatchEvent(new Event('scroll', { bubbles: true }));
    }
    const rows = [...seen.values()].sort((a, b) => a._y - b._y || a._o - b._o)
      .map((r, i) => { delete r._y; delete r._o; r.index = String(i); return r; });
    return JSON.stringify(rows);
    """#
}

// MARK: - 陌生人消息（原生二级页）

struct DYStrangerListScreen: View {
    var isActive = true
    var embedded = false
    /// 同互动页：嵌在信息页右侧时标题让开状态栏
    var topInset: CGFloat = 0
    var onOpen: ((DYConversationRow) -> Void)? = nil
    var onOpeningChanged: (Bool) -> Void = { _ in }
    @ObservedObject private var cache = DYMessageCache.shared
    @Environment(\.dismiss) private var dismiss
    @State private var status = "正在读取陌生人消息…"
    @State private var opening: String?

    /// Merge both sources, then keep the same pin/time ordering as the main list.
    private var allRows: [DYConversationRow] {
        let ids = Set(cache.unfollowedRows.map(\.id))
        return (cache.unfollowedRows + cache.strangerRows.filter { !ids.contains($0.id) }).sorted(by: DYConversationRow.byTimeDesc)
    }

    @ViewBuilder var body: some View {
        if embedded {
            content.safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    Text(DYMsgRoute.stranger.title).font(.headline).padding(.vertical, 14)
                    Divider()
                }
                .frame(maxWidth: .infinity)
                .padding(.top, topInset)
                .background(Color.ddBackground)
            }
        } else {
            content.navigationTitle(DYMsgRoute.stranger.title).navigationBarTitleDisplayMode(.inline)
        }
    }

    private var content: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if allRows.isEmpty {
                    Text(status).font(.footnote).foregroundStyle(Color.primary.opacity(0.6)).padding(28)
                }
                ForEach(allRows) { row in
                    Button { Task { await open(row) } } label: { line(row) }
                        .buttonStyle(.plain)
                        // 同上：不禁用整列（会整列变暗闪一下），防连点靠 open() 里的 guard
                        .accessibilityIdentifier("douyin.stranger.row")
                }
            }
        }
        .background(Color.ddBackground.ignoresSafeArea())
        .foregroundStyle(Color.primary)
        .overlay { if opening != nil { ProgressView().tint(.primary) } }
        .task(id: isActive) { if isActive { await refresh() } else { await DYChatOpener.cancelStrangerScan() } }
    }

    private func refresh() async {
        if DYNativeSwitch.stranger.on, let fetched = await DYNativeStrangers.rows() {
            let rows = cache.applyReadMarks(fetched)
            cache.strangerRows = rows
            cache.strangerUnread = rows.reduce(0) { $0 + (Int($1.badge) ?? 0) }
            Task { await cache.resolveFollow(rows.compactMap(\.sec)) }
            status = rows.isEmpty ? "暂无陌生人消息" : ""
            DYLiveModel.log("DDSTRANGER native rows=\(rows.count) unread=\(cache.strangerUnread ?? 0)")
            return
        }
        guard let web = cache.chatModel.web else { status = "私信页面还没加载好"; return }
        guard let fetched = await DYChatOpener.strangerRows(web) else {
            DYLiveModel.log("DDSTRANGER rows=nil (box not ready)")
            status = "私信页面还没加载好，请稍后重试"; return
        }
        let rows = cache.applyReadMarks(fetched)
        cache.strangerRows = rows
        cache.strangerUnread = rows.reduce(0) { $0 + (Int($1.badge) ?? ($1.badge.isEmpty ? 0 : 1)) }
        Task { await cache.resolveFollow(rows.compactMap(\.sec)) }
        if rows.isEmpty { status = "暂无陌生人消息" }
        DYLiveModel.log("DDSTRANGER rows=\(rows.count) unread=\(cache.strangerUnread ?? 0)")
    }

    private func line(_ row: DYConversationRow) -> some View {
        DYConversationCell(row: row, relation: cache.relationLabel(row), followsMe: cache.followsMe(row))
    }

    /// 共用同一个网页聊天；嵌入模式由父级保存陌生人列表作为返回目的地。
    private func open(_ row: DYConversationRow) async {
        guard isActive, opening == nil else { return }
        // 原生拿到的陌生人会话带真实会话 id：直接按原生聊天打开，不用展开网页面板
        if DYNativeSwitch.stranger.on, DYNativeChat.enabled, row.id.hasPrefix("conversation:"), let onOpen {
            cache.selectedChat = row
            onOpen(row)
            return
        }
        guard let web = cache.chatModel.web else { return }
        opening = row.id
        onOpeningChanged(true)
        defer { opening = nil; onOpeningChanged(false) }
        switch await DYChatOpener.open(row, web: web) {
        case .opened:
            cache.selectedChat = row
            cache.markConversationReadLocally(row.id, lastMessageID: row.lastMessageID)
            if let onOpen { onOpen(row) } else { dismiss() }
        case .notReady, .editorUnavailable: status = "私信页面还没加载好，请稍后重试"
        case .notFound:
            status = "这条会话位置变了，已刷新列表，请再点一次"
            await refresh()
        }
    }
}

/// 根页（fullScreenCover）没有导航栈可退，用左缘右滑关闭
struct DYEdgeSwipeBack: ViewModifier {
    let action: () -> Void
    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 16)
                .onEnded { v in
                    if v.startLocation.x < 30, v.translation.width > 70,
                       abs(v.translation.height) < abs(v.translation.width) {
                        action()
                    }
                }
        )
    }
}

// MARK: - 当前作品转发给抖音朋友

/// 原生转发浮层；官网仅作后台数据与发送桥，登录时才显式进入官网。
struct DYForwardScreen: View {
    @AppStorage(DDChromeMode.key) private var mode = DDChromeMode.classic.rawValue
    private var usesClassicLayout: Bool {
        if #available(iOS 27.1, *) { return DDChromeMode.isClassic(mode) }
        return false
    }
    let item: DYAweme
    var fromOfflineLibrary = false
    var onlineActionsAllowed = true
    /// 概念简洁：分享键在屏幕上的位置（全局坐标）。有值时转发做成从分享键弹出的漫画对话框
    var bubbleAnchor: CGRect? = nil
    /// 对话框形态的关闭（不带系统转场，由对话框自己缩回去）
    var onBubbleClose: (() -> Void)? = nil
    @State private var bubbleShown = false
    @State private var bubbleHeight: CGFloat = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @StateObject private var model = DYForwardWebModel.cachedNative
    @State private var accountPrepared = false
    @State private var selected: DYForwardContact?
    @State private var shareNote = ""
    @State private var pickQuery = ""
    @State private var pickSearched = false
    @State private var panelVisible = false
    @Environment(\.dyForwardCompletion) private var shareCompleted
    @State private var showContacts = false
    @State private var groupsOnly = false
    @State private var query = ""
    @State private var showLogin = false
    @State private var showOtherApps = false
    @State private var copiedLink = false
    @State private var shortLinking = false
    @State private var saving = false
    @State private var saveMessage: String?
    /// 连接过电视才给「设为电视壁纸」；「发到壁纸广场」谁都有。打开面板时查一次
    @State private var tvKnown = false
    @State private var tvLinked = false
    @State private var linkingTV = false
    /// 连过不止一台电视：先问传到哪台
    @State private var pickingTV = false
    @State private var confirmPlaza = false
    /// 可以用来署名的抖音昵称，空 = 没登录
    @State private var plazaName: String?
    @State private var keyboardTop: CGFloat?
    @AppStorage(DYConceptMetrics.capsuleLeftKey) private var capsuleOnLeft = false

    private var tvActions: [DYForwardPanelAction] {
        guard onlineActionsAllowed else { return [] }
        let tv = DTVForward.shared
        let plaza = DYForwardPanelAction(id: DTVForward.plazaID, title: "发到壁纸广场", symbol: "photo.on.rectangle.angled",
                                         detail: plazaClosed ?? (tv.sharing ? "正在发…" : "所有人都能看到"), dimmed: plazaClosed != nil)
        guard tvKnown else { return [plaza] }
        return [.init(id: DTVForward.wallpaperID, title: "设为电视壁纸", symbol: "tv",
                      detail: tv.wallpaperNote ?? (tvLinked ? (DTVAerialLink.all().count > 1 ? "选一台电视" : "传完直接换上") : "先扫一次电视上的码")),
                plaza]
    }
    /// 作者明确关了下载才变灰；自己的作品不受限。抖音没给这个字段的，发的时候再查
    private var plazaClosed: String? {
        if item.limited == true { return "作品没有公开" }
        return item.allowDownload == false && !DTVForward.isMine(item) ? "作者没开放下载" : nil
    }
    private func checkTV() {
        tvKnown = DTVForward.everConnected()
        tvLinked = DTVForward.canSendWallpaper
    }

    private var actions: [DYForwardPanelAction] { tvActions + baseActions }
    private var baseActions: [DYForwardPanelAction] {
        var result: [DYForwardPanelAction] = []
        if !onlineActionsAllowed {
            result.append(.init(id: "copy", title: "复制链接", symbol: "link"))
            if usesClassicLayout || bubbleAnchor != nil {
                result.append(.init(id: "download", title: saving ? "保存中…" : "下载", symbol: "arrow.down.to.line"))
            }
            result.append(.init(id: "other", title: "其他分享", symbol: "square.and.arrow.up"))
            return result
        }
        result.append(.init(id: "copy", title: "复制链接", symbol: "link"))
        if DouyinBridge.primary != nil { result.append(.init(id: "shortlink", title: shortLinking ? "生成中…" : "复制短链", symbol: "link.badge.plus")) }
        if usesClassicLayout || bubbleAnchor != nil { result.append(.init(id: "download", title: saving ? "保存中…" : "下载", symbol: "arrow.down.to.line")) }
        result.append(.init(id: "other", title: "其他分享", symbol: "square.and.arrow.up"))
        if model.loginRequired { result.append(.init(id: "login", title: "登录抖音", symbol: "person.crop.circle")) }
        else if !model.loading && model.contacts.isEmpty { result.append(.init(id: "retry", title: "重新加载", symbol: "arrow.clockwise")) }
        return result
    }
    private var visibleContacts: [DYForwardContact] {
        model.contacts.filter { (!groupsOnly || $0.kind == 2) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }
    private var classicPanel: some View {
        DYNativeForwardPanel(contacts: accountPrepared && onlineActionsAllowed ? model.contacts : [],
                             loading: onlineActionsAllowed && (!accountPrepared || model.loading || model.sending),
                             status: onlineActionsAllowed
                                 ? (accountPrepared ? (model.sendIssue ?? (selected != nil && !model.sending ? "" : saveMessage ?? (copiedLink ? "链接已复制" : model.message))) : "正在加载朋友…")
                                 : (saveMessage ?? (copiedLink ? "链接已复制" : "联网后可私信分享")),
                             actions: actions,
                             onContact: selectRecipient,
                             onAction: perform, onClose: { close() },
                             selectedID: nativeSend ? selected?.id : nil, composer: nativeSend ? shareComposer : nil,
                             onMore: nativeSend && !model.contacts.isEmpty ? { groupsOnly = false; query = ""; showContacts = true } : nil,
                             contactOverride: webPicker ? pickerRow(avatar: 54) : nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
    private var upstreamPanel: some View {
        GeometryReader { geo in
            ZStack {
                theme.media.strongScrim.color(for: scheme).opacity(0.24).ignoresSafeArea()
                    .onTapGesture { close() }
                DYNativeForwardPanel(contacts: accountPrepared ? model.contacts : [], loading: !accountPrepared || model.loading || model.sending,
                                     status: accountPrepared ? (model.sendIssue ?? (selected != nil && !model.sending ? "" : model.message)) : "正在恢复朋友缓存…", actions: accountPrepared ? actions : [],
                                     onContact: selectRecipient,
                                     onAction: perform, onClose: { close() },
                                     selectedID: nativeSend ? selected?.id : nil, composer: nativeSend ? shareComposer : nil,
                                     onMore: nativeSend && !model.contacts.isEmpty ? { groupsOnly = false; query = ""; showContacts = true } : nil,
                                     contactOverride: webPicker ? pickerRow(avatar: 60) : nil)
                    .frame(width: max(0, min(560, geo.size.width - 32)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    /// 概念简洁：转发做成和「更多」一样的玻璃漫画对话框——从分享键左边「咚」地弹出来，尖角指着分享键；点外面收起
    private func bubblePanel(_ anchor: CGRect) -> some View {
        GeometryReader { geo in
            let g = geo.frame(in: .global)
            let a = anchor.offsetBy(dx: -g.minX, dy: -g.minY)
            let tail = DYConceptMetrics.bubbleTail
            // 分享键在左半屏（胶囊靠左）：对话框长在它右边，尖角朝左
            let onLeft = a.midX < geo.size.width / 2
            let width = min(440, max(260, (onLeft ? geo.size.width - a.maxX : a.minX) - 6))
            let h = bubbleHeight
            // 整个对话框按 0.9 显示（排版照原尺寸，以尖角为中心等比缩，里面的网页朋友行也跟着缩，点按坐标不乱）
            let k = DYConceptMetrics.forwardBubbleScale
            // 尖角对着分享键；对话框放不下时整体往上/下挪，尖角在框边上滑（DYSpeechBubble 自己夹住）。按缩后的高度算
            let visualBottom = min(geo.size.height - 8, max(a.midY + DYConceptMetrics.bubbleTailBottom, h * k + 8))
            let tailBottom = (visualBottom - a.midY) / k
            let bottom = a.midY + tailBottom
            ZStack(alignment: .topLeading) {
                Color.black.opacity(bubbleShown ? 0.18 : 0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { DYLiveModel.log("DDFORWARD bubble close src=outside"); close() }
                    .accessibilityHidden(true)
                // 分享键原位：对话框盖住了下面的分享键，再点一下这里就是「再点分享键收回」
                Color.clear
                    .frame(width: max(44, a.width), height: max(44, a.height))
                    .contentShape(Rectangle())
                    .onTapGesture { DYLiveModel.log("DDFORWARD bubble close src=share"); close() }
                    .position(x: a.midX, y: a.midY)
                    .accessibilityLabel("收起转发")
                    .accessibilityAddTraits(.isButton)
                DYNativeForwardPanel(contacts: accountPrepared && onlineActionsAllowed ? model.contacts : [],
                                     loading: onlineActionsAllowed && (!accountPrepared || model.loading || model.sending),
                                     status: onlineActionsAllowed
                                         ? (accountPrepared ? (model.sendIssue ?? (selected != nil && !model.sending ? "" : saveMessage ?? model.message)) : "正在恢复朋友缓存…")
                                         : (saveMessage ?? "联网后可私信分享"),
                                     actions: actions,
                                     onContact: selectRecipient,
                                     onAction: perform, onClose: { close() },
                                     selectedID: nativeSend ? selected?.id : nil, composer: nativeSend ? shareComposer : nil,
                                     onMore: nativeSend && !model.contacts.isEmpty ? { groupsOnly = false; query = ""; showContacts = true } : nil,
                                     contactOverride: webPicker ? pickerRow(avatar: 60) : nil,
                                     bare: true)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(onLeft ? .leading : .trailing, tail)
                    .frame(width: width)
                    .background {
                        GeometryReader { p in Color.clear.preference(key: DYForwardBubbleHeightKey.self, value: p.size.height) }
                    }
                    .glassEffect(.regular.tint(Color.black.opacity(0.6)),
                                 in: DYSpeechBubble(radius: 26, tail: tail, tailBottom: tailBottom, tailOnLeading: onLeft))
                    // 弹出：从分享键那里过冲回弹；收回：快速缩回分享键
                    .scaleEffect((bubbleShown ? 1 : 0.1) * k, anchor: UnitPoint(x: onLeft ? 0 : 1, y: h > 0 ? min(1, max(0, 1 - tailBottom / h)) : 1))
                    .opacity(bubbleShown ? 1 : 0)
                    .position(x: onLeft ? a.maxX + 4 + width / 2 : a.minX - 4 - width / 2, y: bottom - h / 2)
                    .accessibilityIdentifier("douyin.forward.bubble")
            }
            .onPreferenceChange(DYForwardBubbleHeightKey.self) { bubbleHeight = $0 }
        }
        .onAppear { withAnimation(.spring(response: 0.34, dampingFraction: 0.55)) { bubbleShown = true } }
        .sensoryFeedback(.impact(weight: .medium, intensity: 0.8), trigger: bubbleShown) { _, open in open }
    }
    /// TikTok 概念版：转发键在底部横排里，从它旁边长出来的对话框只剩半屏宽。改成贴底的宽面板，只给导航胶囊让位
    private var bottomPanel: some View {
        GeometryReader { geo in
            let frame = geo.frame(in: .global)
            let keyboard = keyboardTop.map { max(0, frame.maxY - $0) } ?? 0
            let reserve = DYConceptMetrics.trailingReserve
            let room = max(0, geo.size.width - reserve - 10)
            let bottom = keyboard > 0 ? keyboard + 8 : 24
            let limit = max(120, geo.size.height - bottom - 60)
            let shape = RoundedRectangle(cornerRadius: 30, style: .continuous)
            ZStack(alignment: capsuleOnLeft ? .bottomTrailing : .bottomLeading) {
                Color.black.opacity(bubbleShown ? 0.3 : 0)
                    .contentShape(Rectangle())
                    .onTapGesture { DYLiveModel.log("DDFORWARD panel close src=outside"); close() }
                    .accessibilityHidden(true)
                // 矮屏（横放）放不下时在面板里上下滑
                ScrollView(.vertical, showsIndicators: false) {
                    DYNativeForwardPanel(contacts: accountPrepared && onlineActionsAllowed ? model.contacts : [],
                                         loading: onlineActionsAllowed && (!accountPrepared || model.loading || model.sending),
                                         status: onlineActionsAllowed
                                             ? (accountPrepared ? (model.sendIssue ?? (selected != nil && !model.sending ? "" : saveMessage ?? model.message)) : "正在恢复朋友缓存…")
                                             : (saveMessage ?? "联网后可私信分享"),
                                         actions: actions,
                                         onContact: selectRecipient,
                                         onAction: perform, onClose: { close() },
                                         selectedID: nativeSend ? selected?.id : nil, composer: nativeSend ? shareComposer : nil,
                                         onMore: nativeSend && !model.contacts.isEmpty ? { groupsOnly = false; query = ""; showContacts = true } : nil,
                                         contactOverride: webPicker ? pickerRow(avatar: 60) : nil,
                                         bare: true, wide: true, typing: keyboard > 0)
                        .fixedSize(horizontal: false, vertical: true)
                        .background {
                            GeometryReader { p in Color.clear.preference(key: DYForwardBubbleHeightKey.self, value: p.size.height) }
                        }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: min(560, room), height: bubbleHeight > 0 ? min(bubbleHeight, limit) : limit)
                .clipShape(shape)
                .glassEffect(.regular.tint(Color.black.opacity(0.6)), in: shape)
                .frame(width: room)
                .padding(capsuleOnLeft ? .trailing : .leading, 10)
                .padding(.bottom, bottom)
                .offset(y: bubbleShown ? 0 : 60)
                .opacity(bubbleShown ? 1 : 0)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("douyin.forward.bottomPanel")
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onPreferenceChange(DYForwardBubbleHeightKey.self) { bubbleHeight = $0 }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { n in
            guard let f = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            withAnimation(.easeOut(duration: 0.25)) { keyboardTop = f.minY }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeOut(duration: 0.25)) { keyboardTop = nil }
        }
        .onAppear { withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) { bubbleShown = true } }
        .sensoryFeedback(.impact(weight: .medium, intensity: 0.8), trigger: bubbleShown) { _, open in open }
    }
    private func close() {
        guard let onBubbleClose else { dismiss(); return }
        withAnimation(.easeIn(duration: 0.16)) { bubbleShown = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.17) { onBubbleClose() }
    }
    var body: some View {
        Group {
            if bubbleAnchor != nil, DDChromeMode(rawValue: mode)?.bottomActions == true { bottomPanel }
            else if let bubbleAnchor { bubblePanel(bubbleAnchor) }
            else if usesClassicLayout { classicPanel } else { upstreamPanel }
        }
        .task(id: copiedLink) {
            guard copiedLink else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            copiedLink = false
        }
        .sheet(isPresented: $showContacts) {
            NavigationStack {
                VStack(spacing: 0) {
                // 自己画的搜索框（不用 .searchable）：转发面板是全屏层里再弹的表单，后面还挂着隐藏网页，
                // 系统搜索栏在这里点了不出键盘。整条可点，点了直接给输入框焦点。
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.themeTextSecondary)
                    // UIKit 输入框：打开就自己要焦点弹键盘（SwiftUI TextField 在这层叠的弹窗里点了没反应，
                    DYForwardSearchField(text: $query, autoFocus: true)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("douyin.forward.search.field")
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.themeTextSecondary) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12).frame(height: 40)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
                .onAppear { DYLiveModel.log("DDFWDSEARCH sheet-appear contacts=\(model.contacts.count)") }
                .padding(.horizontal, 16).padding(.vertical, 8)
                List {
                    // 官方同款：搜索框下先给「我的群聊」入口（全部朋友视图、没在搜索时）
                    if !groupsOnly, query.isEmpty, model.contacts.contains(where: { $0.kind == 2 }) {
                        Button { groupsOnly = true } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "person.2.fill").font(.body)
                                    .frame(width: 44, height: 44)
                                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                                Text("我的群聊").foregroundStyle(.themeTextPrimary)
                                Spacer()
                                Text("\(model.contacts.filter { $0.kind == 2 }.count)").foregroundStyle(.themeTextSecondary)
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.themeTextSecondary)
                            }
                        }
                        .accessibilityIdentifier("douyin.forward.groups")
                    }
                    ForEach(visibleContacts) { contact in
                        HStack(spacing: 12) {
                            CachedAsyncImage(url: contact.avatar.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() }
                                placeholder: { Image(systemName: contact.kind == 2 ? "person.2.circle" : "person.circle") }
                                .frame(width: 44, height: 44).clipShape(Circle())
                            Text(contact.name).foregroundStyle(.themeTextPrimary).lineLimit(1)
                            Spacer(minLength: 8)
                            // 点「发送」= 选中这个人回到分享面板（面板里可捎句话再发，走原来那套确认/防重复）
                            Button("发送") {
                                showContacts = false
                                selectRecipient(contact)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(theme.status.danger.color(for: scheme))
                            .accessibilityIdentifier("douyin.forward.search.send.\(contact.id)")
                        }
                    }
                    if visibleContacts.isEmpty, !query.isEmpty {
                        Text("已加载的朋友里没有「\(query)」").font(.footnote).foregroundStyle(.themeTextSecondary)
                    }
                }
                .listStyle(.plain)
                }
                .navigationTitle(groupsOnly ? "选择群聊" : "选择朋友")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { showContacts = false } } }
            }
        }
        .sheet(isPresented: $showLogin, onDismiss: { Task { await restorePeople() } }) { DYForwardOfficialScreen(item: item) }
        .sheet(isPresented: $showOtherApps) { DYForwardSystemShare(url: item.webURL) }
        // 只连过遥控器的：先扫一次壁纸二维码，连上后接着传，不用再点一遍
        .sheet(isPresented: $linkingTV, onDismiss: {
            checkTV()
            if tvLinked { DTVForward.shared.setWallpaper(item.webURL); close() }
        }) {
            NavigationStack {
                DTVWallpaperView()
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { linkingTV = false }.accessibilityIdentifier("douyin.forward.tv.done") } }
            }
        }
        .alert("传到哪台电视？", isPresented: $pickingTV) {
            ForEach(DTVAerialLink.all(), id: \.self) { tv in
                Button(tv.label) { DTVForward.shared.setWallpaper(item.webURL, to: tv); close() }
            }
            Button("取消", role: .cancel) {}
        }
        .alert("发到壁纸广场？", isPresented: $confirmPlaza) {
            Button("匿名发布") { sharePlaza(signed: false) }
            if let plazaName { Button("用抖音名「\(plazaName)」发布") { sharePlaza(signed: true) } }
            Button("取消", role: .cancel) {}
        } message: { Text("发布后所有人都能看到这个作品。" + (plazaName == nil ? "" : "用抖音名发布会显示你的昵称和头像。") + "只保存链接，不保存视频。作者开放了下载的作品才能发布，请只分享适合当壁纸的作品，如涉及侵权或违规，我们会下架。") }
        .task(id: onlineActionsAllowed) { if onlineActionsAllowed { await restorePeople() } }
        .onAppear {
            panelVisible = true
            checkTV()
            model.presented = true
            model.cancelIdleRelease()
            model.resetRevive()
            model.pickStatus = ""
            let work = item.webURL.lastPathComponent
            model.onPickSent = { [model] contact in
                guard let receipt = DYForwardReceipt(state: "sent", source: "callback", contact: contact,
                                                     workID: work, accountScope: model.accountScope) else { return }
                shareCompleted?(receipt)
                if panelVisible { close() }
            }
            // 对话框形态和「更多」一样不打断播放
            if !usesClassicLayout && bubbleAnchor == nil && !fromOfflineLibrary { DDPlayback.shared.pauseAll(reason: .cover) }
        }
        .onDisappear {
            panelVisible = false
            model.presented = false
            if onlineActionsAllowed { model.cancelPreparation() }
            model.scheduleIdleRelease()
            if !usesClassicLayout && bubbleAnchor == nil && !fromOfflineLibrary { DDPlayback.shared.releaseCover() }
        }
    }
    private var webPicker: Bool { onlineActionsAllowed && !DYForwardWebModel.nativeCard && (!model.layoutFixture || DYForwardWebModel.pickerFixture) }
    private func sharePlaza(signed: Bool) {
        DTVForward.shared.shareToPlaza(item.webURL, video: item.images.isEmpty, signed: signed, own: DTVForward.isMine(item), size: item.plazaSize)
        close()
    }
    private var nativeSend: Bool {
        #if DEBUG
        // 布局测试要看捎句话那一屏；夹具里点发送不会发出任何消息
        if model.layoutFixture, ProcessInfo.processInfo.environment["DOUDUO_FORWARD_COMPOSE_FIXTURE"] == "1" { return true }
        #endif
        return onlineActionsAllowed && DYForwardWebModel.nativeCard && !model.layoutFixture
    }
    private func pickerRow(avatar: CGFloat) -> AnyView {
        let height = avatar + 8 + 42
        return AnyView(VStack(alignment: .leading, spacing: WuWeiDesign.Spacing.sm) {
            if model.pickerReady {
                HStack(spacing: WuWeiDesign.Spacing.sm) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.themeTextSecondary)
                    DYForwardSearchField(text: $pickQuery, placeholder: "搜索朋友")
                        .frame(height: 36)
                    if !pickQuery.isEmpty {
                        Button { pickQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.themeTextSecondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .font(.subheadline)
                .padding(.horizontal, WuWeiDesign.Spacing.md)
                .frame(minHeight: 36)
                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                .padding(.horizontal, WuWeiDesign.Spacing.lg)
                .padding(.bottom, WuWeiDesign.Spacing.xs)
                .task(id: pickQuery) {
                    guard pickSearched || !pickQuery.isEmpty else { return }
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    pickSearched = true
                    model.searchPicker(pickQuery)
                }
            }
            ZStack(alignment: .topLeading) {
                if accountPrepared {
                    DYForwardWebContainer(model: model, url: item.webURL)
                        .id(model.accountScope)
                        .frame(height: 640)
                        .frame(height: height, alignment: .top)
                        .clipped()
                        .opacity(model.pickerReady ? 1 : 0.001)
                        .accessibilityLabel("抖音朋友列表")
                }
                if model.pickerReady && model.pickerCount == 0 && !pickQuery.isEmpty {
                    Text("没有找到「\(pickQuery)」")
                        .font(.subheadline)
                        .foregroundStyle(.themeTextSecondary)
                        .frame(maxWidth: .infinity, minHeight: height)
                        .allowsHitTesting(false)
                }
                if !model.pickerReady {
                    HStack(spacing: WuWeiDesign.Spacing.sm) {
                        if !model.loginRequired { ProgressView() }
                        Text(model.loginRequired ? "登录抖音后显示可转发的朋友" : "正在加载朋友…")
                            .font(.subheadline)
                            .foregroundStyle(.themeTextSecondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: height)
                    .allowsHitTesting(false)
                }
            }
            .frame(height: height)
            if !model.pickStatus.isEmpty {
                Text(model.pickStatus)
                    .font(.subheadline)
                    .foregroundStyle(.themeTextSecondary)
                    .padding(.horizontal, WuWeiDesign.Spacing.lg)
            }
        }
        .onAppear { model.pickerStyle = pickerStyle(avatar: avatar, height: height); model.applyPicker() }
        .onChange(of: scheme) { model.pickerStyle = pickerStyle(avatar: avatar, height: height); model.applyPicker() })
    }
    private func pickerStyle(avatar: CGFloat, height: CGFloat) -> [String: Any] {
        let traits = UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light)
        func css(_ c: UIColor) -> String {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            c.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
            return "rgba(\(Int(r * 255)),\(Int(g * 255)),\(Int(b * 255)),\(String(format: "%.3f", a)))"
        }
        return ["w": 84, "av": Double(avatar), "h": Double(height), "gap": 8, "inset": 16,
                "font": Double(UIFont.preferredFont(forTextStyle: .subheadline).pointSize),
                "color": css(.label), "fill": css(.tertiarySystemFill)]
    }
    private var shareComposer: AnyView? {
        guard let selected else { return nil }
        return AnyView(DYForwardCompose(contact: selected, item: item, note: $shareNote, sending: model.sending,
            requiresVerification: model.requiresVerification(selected, itemURL: item.webURL)) {
            // 原生选人、网页代发：点发送立刻收面板，后台发完弹轻提示
            if DYForwardWebModel.nativeCard, !DYNativeIM.directSendAllowed, !model.layoutFixture {
                if model.sendInBackground(to: selected, item: item, note: shareNote) {
                    shareNote = ""; self.selected = nil
                    if panelVisible { close() }
                } else {
                    DYActionHUD.show("上一条转发还在发送，稍等一下", icon: "hourglass")
                }
                return
            }
            Task {
                if let receipt = await model.send(to: selected, itemURL: item.webURL, note: shareNote, item: item) {
                    shareCompleted?(receipt)
                    shareNote = ""
                    if panelVisible { close() }
                }
            }
        })
    }
    private func selectRecipient(_ contact: DYForwardContact) {
        guard !model.sending else { return }
        selected = selected?.id == contact.id ? nil : contact
        model.sendIssue = nil
    }
    private func restorePeople() async {
        if model.layoutFixture || DYForwardWebModel.pickerFixture { accountPrepared = true; return }
        accountPrepared = false
        await DYMessageCache.shared.prepare()
        model.restorePeople(scope: DYMessageCache.shared.accountScope)
        accountPrepared = true
    }
    private func perform(_ action: String) {
        guard !onlineActionsAllowed || !model.sending else { return }
        switch action {
        case "private", "groups": groupsOnly = action == "groups"; query = ""; showContacts = true
        case "copy":
            DYCopyVideoLink.copy(item); saveMessage = nil; copiedLink = true
            if !usesClassicLayout { model.message = "链接已复制" }
            DYActionHUD.show("链接已复制", icon: "link")
        case "shortlink":
            // 抖音短链（v.douyin.com/xxx/）：接口要页面签名，走主签名页；生成失败就退回长链接
            guard !shortLinking, let bridge = DouyinBridge.primary else { return }
            shortLinking = true
            Task {
                defer { shortLinking = false }
                if let s = try? await bridge.shortLink(for: item.webURL) {
                    UIPasteboard.general.string = DYShareLink.shareText(for: item).replacingOccurrences(of: item.webURL.absoluteString, with: s)
                    saveMessage = nil; copiedLink = true
                    if !usesClassicLayout { model.message = "短链已复制" }
                    DYActionHUD.show("短链已复制", icon: "link")
                } else {
                    saveMessage = "短链生成失败，已改为复制长链接"
                    DYCopyVideoLink.copy(item)
                    DYActionHUD.show("已复制长链接", icon: "link")
                }
            }
        case "download":
            guard !saving else { return }
            saving = true
            saveMessage = "正在保存…"
            Task {
                defer { saving = false }
                do {
                    try await DYSaver.save(item, fromOfflineLibrary: fromOfflineLibrary)
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    saveMessage = item.images.isEmpty ? "视频已保存到相册" : "图集已保存到相册"
                    DYActionHUD.show(saveMessage ?? "已保存", icon: "arrow.down.circle.fill", haptic: false)
                } catch {
                    saveMessage = "保存失败：\(error.localizedDescription)"
                    DYActionHUD.show("保存失败", icon: "exclamationmark.circle.fill")
                }
            }
        case DTVForward.wallpaperID:
            guard tvLinked else { linkingTV = true; return }
            if DTVAerialLink.all().count > 1 { pickingTV = true; return }
            DTVForward.shared.setWallpaper(item.webURL)
            close()
        case DTVForward.plazaID:
            guard plazaClosed == nil else { DYActionHUD.show(item.limited == true ? "作品没有公开，不能分享到壁纸广场" : "作者没有开放下载，不能分享到壁纸广场", icon: "lock.fill", duration: 2.5); return }
            plazaName = DTVForward.signName; confirmPlaza = true
        case "other": showOtherApps = true
        case "login": showLogin = true
        case "retry": model.web?.reload()
        default: break
        }
    }
}

private struct DYForwardSystemShare: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            if completed { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct DYForwardOfficialScreen: View {
    let item: DYAweme
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = DYForwardWebModel()
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    if model.loading { ProgressView() }
                    Text(model.message).font(.footnote).foregroundStyle(.themeTextSecondary)
                    Spacer(minLength: 0)
                }
                .padding()
                .accessibilityIdentifier("douyin.forward.status")
                DYForwardWebContainer(model: model, url: item.webURL)
                    .accessibilityIdentifier("douyin.forward.web")
            }
            .background(GlassBackground())
            .navigationTitle("转发给抖音朋友")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.accessibilityIdentifier("douyin.forward.close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(model.fullPage ? "返回分享" : "完整官网") { model.toggleFullPage() }
                }
            }
        }
        .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }
        .onDisappear {
            model.stop()
            DDPlayback.shared.releaseCover()
        }
    }
}

/// 由官网已加载的分享组件处理选人、登录、签名与视频卡片协议；不拼造私信请求。
@MainActor final class DYForwardWebModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    static let cachedNative = DYForwardWebModel(nativeOnly: true)
    /// 转发走原生：朋友列表直接用私信会话（秒出），视频卡片用私信接口直接发，不再等网页分享框。
    /// 关掉时仍走网页分享框那套
    static var nativeCard: Bool {
        // 默认跟原生私信同开关；设置 › 原生开关 里可单独关掉，退回网页分享框
        DYNativeSwitch.forward.on
    }
    @Published private(set) var accountScope = ""
    @Published var message = "正在打开抖音官方分享面板…"
    @Published var loading = true
    @Published var fullPage = false
    @Published var contacts: [DYForwardContact] = []
    @Published var loginRequired = false
    @Published var sending = false
    @Published var sendIssue: String?
    @Published private(set) var unconfirmedShares = Set<String>()
    @Published var pickerReady = false
    @Published var pickStatus = ""
    var pickerStyle: [String: Any]?
    var onPickSent: ((DYForwardContact) -> Void)?
    private var pickPending: (contact: DYForwardContact, id: UUID)?
    private var pickerApply: Task<Void, Never>?
    let nativeOnly: Bool
    let layoutFixture: Bool
    var expectedID = ""
    weak var web: WKWebView?
    var retainedWeb: WKWebView?
    private var preparationCancelled = false
    private var dispatched = false
    private var readyForSend = false
    private var bridgeFailed = false
    private var navigationGeneration = UUID()
    private var lastRemoteRefresh: Date?
    private var opening: Task<Void, Never>?
    /// 转发面板正开着：后台预热不许换页（会把正在用的朋友列表换掉）
    var presented = false
    /// 发送时网页挂在这里（主窗口里一个看不见的 1×1 小格子）：不在窗口里的 WKWebView 脚本会被限速
    private static let preloadHolder: UIView = {
        let v = UIView(frame: CGRect(x: -4, y: -4, width: 1, height: 1))
        v.isUserInteractionEnabled = false
        v.clipsToBounds = true
        v.alpha = 0.01
        return v
    }()
    /// 刷视频时不再预加载分享网页：网页只在点发送时才建、才加载，发完闲置一会就整个释放
    private var idleRelease: Task<Void, Never>?
    static let idleReleaseSeconds: Double = 45
    func scheduleIdleRelease() {
        idleRelease?.cancel()
        guard nativeOnly, !layoutFixture, !Self.pickerFixture, retainedWeb != nil || web != nil else { return }
        idleRelease = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleReleaseSeconds))
            guard let self, !Task.isCancelled else { return }
            self.releaseIdleWeb()
        }
    }
    func cancelIdleRelease() { idleRelease?.cancel(); idleRelease = nil }
    private func releaseIdleWeb() {
        guard !presented, !sending, backgroundSend == nil, let w = retainedWeb ?? web else { return }
        opening?.cancel(); opening = nil; reviving?.cancel(); reviving = nil
        w.stopLoading()
        w.navigationDelegate = nil; w.uiDelegate = nil
        w.removeFromSuperview()
        retainedWeb = nil; web = nil
        readyForSend = false; bridgeFailed = false; pickerReady = false
        expectedID = ""; navigationGeneration = UUID()
        DYLiveModel.log("DDFORWARD web-release idle")
    }

    /// 把网页挂回主窗口里看不见的小格子（预热和面板关闭后共用）
    static func park(_ web: WKWebView) {
        guard web.superview == nil || web.window == nil, let window = keyWindow() else { return }
        if preloadHolder.superview !== window { window.addSubview(preloadHolder) }
        web.removeFromSuperview()
        web.frame = CGRect(x: 0, y: 0, width: max(320, window.bounds.width), height: 640)
        preloadHolder.addSubview(web)
    }
    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
    }
    init(nativeOnly: Bool = false) {
        self.nativeOnly = nativeOnly
        #if DEBUG && targetEnvironment(simulator)
        self.layoutFixture = nativeOnly && ProcessInfo.processInfo.environment["DOUDUO_FORWARD_LAYOUT_FIXTURE"] == "1"
        #else
        self.layoutFixture = false
        #endif
        super.init()
        #if DEBUG && targetEnvironment(simulator)
        if layoutFixture {
            contacts = (1...9).map { .init(id: "layout-fixture-\($0)", name: "合成测试\($0)", avatar: nil, kind: $0 == 9 ? 2 : 1) }
            if DYMessageFixture.enabled {
                contacts = [.init(id: "1|fixture-user-a", name: ProcessInfo.processInfo.environment["DOUDUO_FORWARD_LONG_NAMES"] == "1" ? "用于验证动态字体与两行截断的长联系人名称" : "青禾", avatar: nil, kind: 1),
                    .init(id: "2|fixture-group", name: "一起去看海", avatar: nil, kind: 2)]
                accountScope = DYMessageFixture.scope
            }
            loading = false; message = "合成布局测试（不会发送消息）"
        }
        #endif
    }

    func restorePeople(scope: String) {
        if accountScope != scope {
            stop(); web?.navigationDelegate = nil; retainedWeb = nil; web = nil
            navigationGeneration = UUID(); accountScope = scope
            readyForSend = false; bridgeFailed = false; sending = false; lastRemoteRefresh = nil; expectedID = ""
        }
        let cache = DYPeopleCache.shared
        cache.activate(scope: scope)
        if contacts != cache.contacts { contacts = cache.contacts }
        loading = !cache.hasContactsSnapshot
        message = cache.hasContactsSnapshot ? "已恢复朋友缓存，后台同步变化" : "正在加载分享联系人…"
        DYLiveModel.log("DDPEOPLE restore contacts=\(contacts.count) warm=\(retainedWeb != nil)")
        if nativeOnly, DYNativeChat.enabled, !layoutFixture {
            // 先用私信页手上的会话按最近聊天时间排一遍（秒排），网络刷新回来再校准
            let recent = Self.recentOrder(Array(DYNativeIM.shared.conversations.values))
            if cache.reorderContacts(recent: recent, scope: scope) { contacts = cache.contacts }
            refreshNativeContacts(scope: scope)
            return
        }
        if let web, !sending {
            // 官网没有好友变更游标：温上下文仅本地差异扫描，最多每5分钟后台校准一次来源快照。
            if lastRemoteRefresh.map({ Date().timeIntervalSince($0) >= 300 }) ?? true { web.reload() }
            else { openPanel() }
        }
    }
    private struct Snapshot: Decodable {
        let state: String; let items: [DYForwardContact]
        let isDelta: Bool?; let removed: [String]?; let revision: String?
    }
    /// 会话按最后一条消息时间倒序，转成转发联系人 id（单聊 "1|对方uid"，群聊 "2|会话id"）
    static func recentOrder(_ convs: [DYIMConversation]) -> [String] {
        convs.filter { !$0.hiddenInMainList && ($0.type == 1 || $0.type == 2) && !$0.onlySystem }
            .sorted { ($0.last?.createdMS ?? 0) > ($1.last?.createdMS ?? 0) }
            .map { "\($0.type)|" + ($0.type == 1 ? String($0.peerUID) : $0.id) }
    }
    private var nativeLoad: Task<Void, Never>?
    private var nativeConversationIDs: [String: String] = [:]
    private func refreshNativeContacts(scope: String) {
        nativeLoad?.cancel()
        nativeLoad = Task { [weak self] in
            let t0 = Date()
            do {
                let all = try await DYNativeIM.shared.loadConversations(maxPages: 10)
                guard let self, !Task.isCancelled, self.accountScope == scope else { return }
                let list = all.filter { !$0.hiddenInMainList && ($0.type == 1 || $0.type == 2) && !$0.onlySystem }
                    .sorted { ($0.last?.createdMS ?? 0) > ($1.last?.createdMS ?? 0) }
                var users: [String: DYIMUser] = [:]
                if let bridge = DouyinBridge.primary {
                    users = await DYNativeIM.shared.users(list.filter { $0.type == 1 }.map { ($0.peerUID, $0.peerSec) }, bridge: bridge)
                } else {
                    for c in list where c.type == 1 { if let u = DYNativeIM.shared.cachedUser(uid: c.peerUID) { users[String(c.peerUID)] = u } }
                }
                guard !Task.isCancelled, self.accountScope == scope else { return }
                var ids: [String: String] = [:]
                let rows: [DYForwardContact] = list.compactMap { c in
                    let u = users[String(c.peerUID)]
                    let name = c.type == 1 ? (u?.name ?? "") : (c.name.isEmpty ? "群聊" : c.name)
                    guard !name.isEmpty else { return nil }
                    let id = "\(c.type)|" + (c.type == 1 ? String(c.peerUID) : c.id)
                    ids[id] = c.id
                    return DYForwardContact(id: id, name: name, avatar: c.type == 1 ? u?.avatar : (c.avatar.isEmpty ? nil : c.avatar),
                                            kind: c.type, secUid: c.type == 1 ? (c.peerSec.isEmpty ? u?.sec : c.peerSec) : nil)
                }
                self.nativeConversationIDs = ids
                let cache = DYPeopleCache.shared
                cache.mergeContacts(rows, scope: scope, complete: false)
                // 合并会保留缓存旧顺序，这里按最近聊天时间重排：刚聊过的排最前
                cache.reorderContacts(recent: rows.map(\.id), scope: scope)
                self.contacts = cache.contacts
                self.loading = false; self.loginRequired = false
                if !self.sending { self.message = self.contacts.isEmpty ? "还没有可转发的私信朋友" : "选择朋友转发当前作品" }
                DYLiveModel.log("DDFORWARD native-list n=\(rows.count) groups=\(rows.filter { $0.kind == 2 }.count) convs=\(all.count) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            } catch {
                guard let self, !Task.isCancelled, self.accountScope == scope else { return }
                self.loading = false
                if case DYIMError.noLogin = error {
                    self.loginRequired = true
                    self.message = "请先登录抖音，再选择朋友"
                } else {
                    self.message = self.contacts.isEmpty ? "朋友列表加载失败，请稍后重试" : "已显示朋友缓存"
                }
                DYLiveModel.log("DDFORWARD native-list fail \(error.localizedDescription)")
            }
        }
    }
    private var backgroundSend: Task<Void, Never>?
    private(set) var sendingInBackground = false
    /// 点发送立刻关面板，后台交给网页分享框发；发完用轻提示告诉结果（成功 / 失败都只提示一次，绝不自动重发）
    func sendInBackground(to contact: DYForwardContact, item: DYAweme, note: String) -> Bool {
        guard !sending, backgroundSend == nil else { return false }
        sendingInBackground = true
        let name = contact.name
        DYLiveModel.log("DDFORWARD bg-send start kind=\(contact.kind) note=\(!note.isEmpty)")
        backgroundSend = Task { [weak self] in
            guard let self else { return }
            let t0 = Date()
            let receipt = await self.send(to: contact, itemURL: item.webURL, note: note, item: item)
            self.sendingInBackground = false; self.backgroundSend = nil
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            if receipt != nil {
                DYActionHUD.show("已发送给 \(name)", icon: "paperplane.fill", duration: 2.5)
            } else {
                let why = self.message.hasPrefix("正在") || self.message.isEmpty ? "转发没有完成，尚未发送，请重试" : self.message
                DYActionHUD.show(why, icon: "exclamationmark.circle.fill", duration: 3.5)
            }
            DYLiveModel.log("DDFORWARD bg-send done ok=\(receipt != nil) ms=\(ms) msg=\(self.message)")
            if !self.presented { self.scheduleIdleRelease() }
        }
        return true
    }
    func send(to contact: DYForwardContact, itemURL: URL, note: String = "", item: DYAweme? = nil) async -> DYForwardReceipt? {
        // 好友列表是原生的；发送只在总闸打开时才走私信接口直发，否则交给后台网页分享框（官方 confirmSharee）
        if Self.nativeCard, DYNativeIM.directSendAllowed, !layoutFixture, let item, let conv = nativeConversationIDs[contact.id] {
            return await sendNative(to: contact, conversationID: conv, item: item, note: note)
        }
        #if DEBUG && targetEnvironment(simulator)
        if layoutFixture && DYMessageFixture.enabled && ProcessInfo.processInfo.environment["DOUDUO_SHARE_LAYOUT"] == "1" {
            guard !sending, contacts.contains(contact) else { return nil }
            sending = true; preparationCancelled = false; dispatched = false
            defer { sending = false; dispatched = false }
            let delay = ProcessInfo.processInfo.environment["DOUDUO_SHARE_DELAY"]
            dispatched = delay == "dispatched"
            try? await Task.sleep(for: .milliseconds(delay == nil ? 350 : 5000))
            guard !preparationCancelled, !Task.isCancelled else { return nil }
            dispatched = true
            return DYForwardReceipt(state: "sent", source: "callback", contact: contact,
                workID: itemURL.lastPathComponent, accountScope: DYMessageFixture.scope)
        }
        #endif
        guard !layoutFixture else { message = "合成布局测试：未发送任何消息"; return nil }
        guard !sending, !requiresVerification(contact, itemURL: itemURL), contacts.contains(where: { $0.id == contact.id }) else { return nil }
        let account = accountScope, target = itemURL.lastPathComponent
        var confirmed = false
        sendIssue = nil
        preparationCancelled = false; dispatched = false
        sending = true; message = "正在准备转发…"
        idleRelease?.cancel(); idleRelease = nil
        defer { if accountScope == account { sending = false; dispatched = false; if !confirmed { sendIssue = message } } }
        await DYMessageCache.shared.prepare()
        guard DYMessageCache.shared.accountScope == account else { message = "登录账号已变化，尚未发送，请重新打开分享"; return nil }
        let deadline = Date().addingTimeInterval(sendingInBackground ? 30 : 15)
        // 原生选人时面板里没挂网页：没预热过就现建一个挂到看不见的小格子里
        if web == nil, nativeOnly {
            let w = retainedWeb ?? DYForwardWebContainer.makeWeb(model: self)
            if retainedWeb == nil { retainedWeb = w }
            web = w; w.navigationDelegate = self; w.uiDelegate = self
            if w.window == nil { Self.park(w) }
            DYLiveModel.log("DDFORWARD send web-create")
        }
        while web == nil && Date() < deadline {
            guard !Task.isCancelled, !preparationCancelled, accountScope == account else { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let web, accountScope == account else { return nil }
        // A navigation to this work may already be in flight. Do not restart it.
        if expectedID != target || (web.url == nil && !web.isLoading) {
            readyForSend = false; bridgeFailed = false; loginRequired = false; expectedID = target
            web.load(URLRequest(url: itemURL))
        } else if !readyForSend, !web.isLoading, web.url?.lastPathComponent == target {
            openPanel()
        }
        while !readyForSend && Date() < deadline && !loginRequired && !bridgeFailed {
            guard !Task.isCancelled, !preparationCancelled, accountScope == account, expectedID == target else { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !Task.isCancelled, !preparationCancelled, accountScope == account, expectedID == target else { return nil }
        guard readyForSend else { message = loginRequired ? "请先登录抖音，尚未发送" : "转发组件尚未就绪，尚未发送，请稍后重试"; return nil }
        dispatched = true
        message = "正在发送，请稍候…可关闭面板"
        do {
            let raw = try await web.callAsyncJavaScript(
                "return JSON.stringify(await window.__ddNativeForward.send(expected, recipient, note));",
                arguments: ["expected": expectedID, "recipient": contact.id, "note": note], contentWorld: .page) as? String
            guard accountScope == account, expectedID == target else { return nil }
            let data = raw?.data(using: .utf8)
            let response = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
            if ["unconfirmed", "note-rejected", "note-unconfirmed"].contains(response?["state"] ?? "unconfirmed") {
                unconfirmedShares.insert(account + "|" + target + "|" + contact.id)
            }
            switch response?["state"] {
            case "sent":
                if let receipt = DYForwardReceipt(state: response?["state"], source: response?["source"], contact: contact,
                    workID: target, accountScope: account) {
                    confirmed = true
                    message = "分享成功"
                    return receipt
                }
                message = "发送未确认，请到抖音消息核对，勿重复发送"
            case "note-unavailable": message = "捎句话暂不可用，尚未发送，请稍后重试或清空附言"
            case "note-rejected": message = "视频已分享，但捎句话未发送成功，请到消息中核对，勿重复分享"
            case "note-unconfirmed": message = "视频已分享，捎句话发送结果未确认，请到消息中核对，勿重复分享"
            case "rejected": message = "抖音未接受本次转发，请到消息中核对"
            case "missing-recipient" where contact.kind == 2: message = "这个群暂时只能在抖音 App 里转发，尚未发送"
            case "missing-recipient" where Self.nativeCard: message = "网页分享列表里没有这位朋友，尚未发送；可在抖音 App 里转发"
            case "not-ready", "wrong-work", "missing-recipient": message = "当前作品或朋友列表已变化，请重新打开转发"
            default: message = "发送未确认，请到抖音消息核对，勿重复发送"
            }
            DYLiveModel.log("DDFORWARD send=\(response?["state"] ?? "unconfirmed") kind=\(contact.kind) source=\(response?["source"] ?? "unknown") elapsed_ms=\(response?["elapsed_ms"] ?? "unknown")")
        } catch {
            guard accountScope == account, expectedID == target else { return nil }
            message = "发送未确认，请到抖音消息核对，勿重复发送"
            unconfirmedShares.insert(account + "|" + target + "|" + contact.id)
            let failure = error as NSError
            DYLiveModel.log("DDFORWARD send=unconfirmed source=webkit code=\(failure.code)")
        }
        return nil
    }

    /// 原生发卡片：照网页官方转发发出的 aweType 800 卡片拼字段，私信接口直接发；
    /// 服务端回执带回同一个 client_message_id 才算成功，否则一律「未确认」，绝不自动重发。
    private func sendNative(to contact: DYForwardContact, conversationID: String, item: DYAweme, note: String) async -> DYForwardReceipt? {
        guard !sending, !requiresVerification(contact, itemURL: item.webURL) else { return nil }
        let account = accountScope, target = item.id
        var confirmed = false
        sendIssue = nil; preparationCancelled = false; dispatched = false
        sending = true; message = "正在发送…"
        defer { if accountScope == account { sending = false; dispatched = false; if !confirmed { sendIssue = message } } }
        func image(_ s: String?) -> [String: Any]? {
            guard let s, let u = URL(string: s) else { return nil }
            // uri = 去掉 /obj/ 前缀和 ~tplv 处理参数、扩展名后的图片路径（网页卡片里就是这样）
            var path = u.path
            if path.hasPrefix("/obj/") { path.removeFirst(5) } else if path.hasPrefix("/") { path.removeFirst() }
            if let r = path.range(of: "~") { path = String(path[..<r.lowerBound]) }
            if let dot = path.range(of: ".", options: .backwards), path.distance(from: dot.lowerBound, to: path.endIndex) <= 5 { path = String(path[..<dot.lowerBound]) }
            return ["uri": path, "url_list": [s]]
        }
        var card: [String: Any] = ["itemId": item.id, "content_title": item.desc]
        if let uid = item.author.uid, !uid.isEmpty { card["uid"] = uid }
        if let c = image(item.cover) { card["cover_url"] = c }
        if let a = image(item.author.avatar) { card["content_thumb"] = a }
        if item.width > 0, item.height > 0 { card["cover_width"] = Int(item.width); card["cover_height"] = Int(item.height) }
        dispatched = true
        let t0 = Date()
        do {
            let r = try await DYNativeIM.shared.sendVideoCardReceipt(card, to: conversationID)
            guard accountScope == account else { return nil }
            DYLiveModel.log("DDFORWARD native-card sent kind=\(contact.kind) server=\(r.serverID > 0) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            confirmed = true
            message = "分享成功"
            let receipt = DYForwardReceipt(state: "sent", source: "callback", contact: contact, workID: target, accountScope: account)
            let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                do { _ = try await DYNativeIM.shared.sendTextReceipt(text, to: conversationID) }
                catch {
                    DYLiveModel.log("DDFORWARD native-note fail \(error)")
                    confirmed = false
                    message = "视频已分享，但捎句话未发送成功，请到消息中核对，勿重复分享"
                    unconfirmedShares.insert(account + "|" + target + "|" + contact.id)
                    return nil
                }
            }
            return receipt
        } catch {
            guard accountScope == account else { return nil }
            DYLiveModel.log("DDFORWARD native-card fail kind=\(contact.kind) \(error) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            switch error {
            case DYIMError.rejected(let why) where why == "会话信息刷新失败" || why == "身份令牌获取失败":
                message = "转发准备失败，尚未发送，请稍后重试"
            case DYIMError.sessionKicked:
                message = "抖音把这次转发判为异常，登录可能已失效，请重新登录"
                unconfirmedShares.insert(account + "|" + target + "|" + contact.id)
            case DYIMError.noLogin:
                message = "请先登录抖音，尚未发送"
            case DYIMError.rejected:
                message = "抖音未接受本次转发，请到消息中核对"
            default:
                message = "发送未确认，请到抖音消息核对，勿重复发送"
                unconfirmedShares.insert(account + "|" + target + "|" + contact.id)
            }
            return nil
        }
    }

    func requiresVerification(_ contact: DYForwardContact, itemURL: URL) -> Bool {
        unconfirmedShares.contains(accountScope + "|" + itemURL.lastPathComponent + "|" + contact.id)
    }

    /// Closing cancels only preparation. An accepted request remains tracked and is never retried.
    func cancelPreparation() {
        // 后台代发不受面板关闭影响
        guard sending, !dispatched, !sendingInBackground else { return }
        preparationCancelled = true
        message = "已取消，尚未发送"
    }

    func stop() { cancelPreparation(); opening?.cancel(); opening = nil; web?.stopLoading() }
    /// 温启动：网页仍在上一条作品且分享组件已就绪，只做一次差异扫描，不重新加载页面。
    func warmPanel() {
        guard let web, web.url?.lastPathComponent == expectedID else { return }
        openPanel()
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationGeneration = UUID(); readyForSend = false; bridgeFailed = false; opening?.cancel()
        pickerReady = false
    }
    @Published var pickerCount = -1
    static var pickerFixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["DOUDUO_PICKER_FIXTURE"] == "1"
        #else
        false
        #endif
    }
    private var pickSearching = false
    private var reviving: Task<Void, Never>?
    private var reviveCount = 0
    func resetRevive() { reviveCount = 0 }
    /// 网页分享浮层「外壳还在、朋友被清空」时用：先让浮层收起再重新悬停叫出来，等朋友真的回来再排版。
    /// 每次打开最多 5 次，避免官网一直不给时空转
    static let reviveJS = #"""
    (() => {
      const entry = document.querySelector('[data-e2e="video-share-icon-container"]') || document.querySelector('[data-e2e="video-player-share"]');
      const panel = document.querySelector('[data-e2e="video-share-container"]');
      if (panel && panel.querySelector('[data-userid]')) return 'rows';
      if (!entry) return 'no-entry';
      for (let node = entry, depth = 0; node && depth < 5; node = node.parentElement, depth++) {
        const key = Object.keys(node).find(k => k.startsWith('__reactProps'));
        const props = key && node[key];
        if (!props || typeof props.onMouseEnter !== 'function') continue;
        const ev = {currentTarget: node, target: entry, relatedTarget: document.body, preventDefault(){}, stopPropagation(){}};
        if (typeof props.onMouseLeave === 'function') props.onMouseLeave(ev);
        setTimeout(() => props.onMouseEnter(ev), 60);
        return 'rehover';
      }
      return 'no-hover';
    })()
    """#
    private func revivePicker() {
        guard reviving == nil, reviveCount < 5, let web, !fullPage else { return }
        reviveCount += 1
        let work = expectedID, attempt = reviveCount
        reviving = Task { [weak self, weak web] in
            defer { self?.reviving = nil }
            for round in 0..<24 {
                guard let self, let web, !Task.isCancelled, self.presented, self.expectedID == work else { return }
                let state = (try? await web.evaluateJavaScript(Self.reviveJS) as? String) ?? "nil"
                if state == "rows" {
                    DYLiveModel.log("DDPICK revive ok attempt=\(attempt) round=\(round)")
                    self.applyPicker()
                    return
                }
                if round == 0 || state != "rehover" { DYLiveModel.log("DDPICK revive attempt=\(attempt) round=\(round) state=\(state)") }
                // 悬停后给官网一点时间把朋友填回来，再看
                try? await Task.sleep(for: .milliseconds(round % 4 == 0 ? 600 : 250))
            }
            DYLiveModel.log("DDPICK revive fail attempt=\(attempt)")
        }
    }
    func searchPicker(_ q: String) {
        pickSearching = !q.isEmpty
        guard let web else { return }
        Task {
            let ok = (try? await web.callAsyncJavaScript("return window.__ddPicker ? window.__ddPicker.search(q) : false;",
                                                         arguments: ["q": q], contentWorld: .page) as? Bool) ?? false
            DYLiveModel.log("DDPICK search len=\(q.count) ok=\(ok)")
        }
    }
    func applyPicker() {
        pickerApply?.cancel()
        guard let style = pickerStyle, let web, !fullPage else { return }
        let generation = navigationGeneration, work = expectedID
        pickerApply = Task { [weak self, weak web] in
            // 网页容器可能先出现，好友行稍后才填入；独立等到网页完成，不依赖缓存扫描回调。
            let maxAttempts = 80
            for attempt in 0..<maxAttempts {
                guard let self, !Task.isCancelled, let web, self.web === web,
                      self.navigationGeneration == generation, self.expectedID == work,
                      web.url?.lastPathComponent == work else { return }
                let n = (try? await web.callAsyncJavaScript("return window.__ddPicker ? window.__ddPicker.apply(cfg) : -1;",
                                                             arguments: ["cfg": style], contentWorld: .page) as? Int) ?? -2
                guard !Task.isCancelled, self.web === web, self.navigationGeneration == generation,
                      self.expectedID == work, web.url?.lastPathComponent == work else { return }
                if n > 0 || attempt == maxAttempts - 1 { DYLiveModel.log("DDPICK apply n=\(n) attempt=\(attempt)") }
                if n > 0 { self.pickerReady = true; return }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }
    private struct PickEvent: Decodable { let k: String; let uid: String?; let name: String?; let text: String?; let trusted: Bool?; let total: String? }
    func pickEvent(_ raw: String) {
        guard let e = raw.data(using: .utf8).flatMap({ try? JSONDecoder().decode(PickEvent.self, from: $0) }) else { return }
        switch e.k {
        case "focus":
            DYLiveModel.log("DDPICK webfocus \(e.text ?? "")")
        case "count":
            let n = Int(e.text ?? "") ?? -1
            if n != pickerCount { DYLiveModel.log("DDPICK count=\(n) total=\(e.total ?? "-")") }
            pickerCount = n
            // 网页的分享浮层是「悬停」弹出来的，复用同一个网页再开时过几秒会被官网自己收掉（容器还在、朋友全没了）。
            // 面板开着、没在搜索时看到这种「空了」就重新悬停一次把朋友叫回来
            if n == 0, e.total == nil, presented, pickerReady, !pickSearching { revivePicker() }
        case "tap":
            let uid = e.uid ?? "", name = e.name ?? ""
            DYLiveModel.log("DDPICK tap trusted=\(e.trusted ?? false) kind=\(contacts.first { $0.id.hasSuffix("|" + uid) }?.kind ?? 0)")
            guard !uid.isEmpty else { return }
            let contact = contacts.first { $0.id.hasSuffix("|" + uid) } ?? DYForwardContact(id: "1|" + uid, name: name, avatar: nil, kind: 1)
            let token = UUID()
            pickPending = (contact, token)
            pickStatus = "正在发送给\(contact.name)…"
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard let self, self.pickPending?.id == token else { return }
                self.pickPending = nil
                self.pickStatus = "已点发送，暂未收到抖音的结果"
                DYLiveModel.log("DDPICK result=timeout")
            }
        case "text":
            guard let pending = pickPending, let text = e.text else { return }
            if text.count <= 12 { DYLiveModel.log("DDPICK text=\(text)") }
            if text.range(of: "分享成功|发送成功|已分享|已发送", options: .regularExpression) != nil {
                pickPending = nil
                pickStatus = "已发送给\(pending.contact.name)"
                DYLiveModel.log("DDPICK result=sent")
                onPickSent?(pending.contact)
            } else if text.range(of: "失败|异常|频繁|重试|请登录|重新登录", options: .regularExpression) != nil {
                pickPending = nil
                pickStatus = "发送失败：\(text)"
                DYLiveModel.log("DDPICK result=fail")
            }
        default: break
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if Self.pickerFixture { loading = false; applyPicker(); return }
        guard webView.url?.lastPathComponent == expectedID else {
            DYLiveModel.log("DDFORWARD finish-mismatch url=\(webView.url?.path ?? "-") expected=\(expectedID.suffix(6))")
            return
        }
        lastRemoteRefresh = Date(); openPanel()
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { fail() }
    }
    private func fail() {
        DYLiveModel.log("DDFORWARD web-fail url=\(web?.url?.path ?? "-")")
        readyForSend = false; bridgeFailed = true; loading = false
        message = contacts.isEmpty ? "官网加载失败，请关闭后重试" : "已显示朋友缓存，后台同步暂时失败"
    }
    func toggleFullPage() {
        fullPage.toggle()
        if fullPage {
            opening?.cancel()
            web?.evaluateJavaScript("document.getElementById('dd-forward-focus')?.remove()")
            message = "抖音官网：请核对朋友后再发送"
            loading = false
        } else { openPanel() }
    }
    private var captchaAsked = false
    private func onCaptchaPage() async -> Bool {
        guard let web else { return false }
        let title = (try? await web.evaluateJavaScript("document.title") as? String) ?? ""
        return title.contains("验证码")
    }
    private func passCaptcha(generation: UUID, account: String, work: String) async {
        guard let url = web?.url, !captchaAsked else {
            loading = false; readyForSend = false; bridgeFailed = true
            message = "抖音要求安全验证，请稍后再试"
            DYLiveModel.log("DDFORWARD captcha skip asked=\(captchaAsked)")
            return
        }
        captchaAsked = true
        message = "抖音要求先完成安全验证"
        DYLiveModel.log("DDFORWARD captcha present")
        var lastReload = Date()
        let ok = await DYCaptchaPage.run(url: url, reason: "读取转发朋友", probe: { [weak self] in
            guard let self, let web = self.web else { return false }
            if await self.onCaptchaPage() {
                if !web.isLoading, Date().timeIntervalSince(lastReload) > 8 { lastReload = Date(); web.reload() }
                return false
            }
            let n = (try? await web.evaluateJavaScript("document.querySelectorAll('[data-e2e]').length") as? Int) ?? 0
            return n > 0
        })
        DYLiveModel.log("DDFORWARD captcha ok=\(ok)")
        guard navigationGeneration == generation, accountScope == account, expectedID == work else { return }
        if ok {
            if await onCaptchaPage() { web?.reload() }
            openPanel()
        } else {
            loading = false; readyForSend = false; bridgeFailed = true
            message = "需要先完成抖音安全验证才能读取朋友"
        }
    }
    private func openPanel() {
        opening?.cancel()
        guard !fullPage else { return }
        loading = nativeOnly ? !DYPeopleCache.shared.hasContactsSnapshot : true
        loginRequired = false; bridgeFailed = false
        if !sending { message = nativeOnly && !contacts.isEmpty ? "已显示朋友缓存，后台同步变化" : nativeOnly ? "正在加载分享联系人…" : "正在打开抖音官方分享面板…" }
        let generation = navigationGeneration, account = accountScope, work = expectedID
        DYLiveModel.log("DDFORWARD open-start work=\(work.suffix(6)) web=\(web != nil) inWindow=\(web?.window != nil) url=\(web?.url?.path ?? "-") scope=\(account.isEmpty ? "empty" : "ok") cache=\(DYPeopleCache.shared.scope == account)")
        opening = Task { [weak self] in
            var lastState = ""
            var startedPicker = false
            for round in 0..<80 {
                guard !Task.isCancelled, let self, let web = self.web,
                      self.navigationGeneration == generation, self.accountScope == account, self.expectedID == work else {
                    DYLiveModel.log("DDFORWARD open-abort round=\(round) cancelled=\(Task.isCancelled) web=\(self?.web != nil) gen=\(self?.navigationGeneration == generation) scope=\(self?.accountScope == account) work=\(self?.expectedID == work)")
                    return
                }
                let t0 = CACurrentMediaTime()
                let raw = try? await web.evaluateJavaScript(Self.openPanelJS) as? String
                let ms = Int((CACurrentMediaTime() - t0) * 1000)
                let state = raw.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }?["state"] ?? "nil"
                if state != lastState || ms > 1500 {
                    DYLiveModel.log("DDFORWARD open-state round=\(round) state=\(state) jsMs=\(ms) url=\(web.url?.path ?? "-") inWindow=\(web.window != nil)")
                    lastState = state
                }
                if state != "ready", state != "login", round % 3 == 2, await self.onCaptchaPage() {
                    guard self.presented else {
                        // 后台预热撞上安全验证：不弹验证页打扰，等用户真点开转发时再走验证
                        self.readyForSend = false; self.loading = false; self.expectedID = ""
                        DYLiveModel.log("DDFORWARD preload captcha-defer")
                        return
                    }
                    await self.passCaptcha(generation: generation, account: account, work: work)
                    return
                }
                if let raw,
                   let data = raw.data(using: .utf8),
                   let response = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                   let state = response["state"], state == "ready" || state == "login" {
                    guard !Task.isCancelled, self.navigationGeneration == generation, self.accountScope == account, self.expectedID == work else { return }
                    if self.nativeOnly {
                        guard web.url?.lastPathComponent == work else { return }
                        if state == "login" {
                            DYLiveModel.log("DDFORWARD native login-required")
                            self.readyForSend = false; self.loginRequired = true; self.loading = false
                            self.message = self.contacts.isEmpty ? "登录抖音后显示可转发的朋友" : "已显示朋友缓存，登录抖音后可转发"
                            return
                        }
                        // 网页直接显示好友行，不需要等待原生缓存扫描或回执组件就绪。
                        if !startedPicker {
                            startedPicker = true
                            self.applyPicker()
                        }
                        let json = try? await web.callAsyncJavaScript("return JSON.stringify(window.__ddNativeForward.read(expected, true));", arguments: ["expected": work], contentWorld: .page) as? String
                        let parsed = json.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
                        if parsed?.state != lastState {
                            DYLiveModel.log("DDFORWARD read state=\(parsed?.state ?? (json == nil ? "js-nil" : "decode-fail")) items=\(parsed?.items.count ?? -1)")
                            lastState = parsed?.state ?? "nil"
                        }
                        if let snapshot = parsed,
                           snapshot.state == "ready" || snapshot.state == "empty" {
                            guard !Task.isCancelled, self.navigationGeneration == generation, self.accountScope == account, self.expectedID == work else { return }
                            let cache = DYPeopleCache.shared
                            guard cache.scope == account else { DYLiveModel.log("DDFORWARD drop scope-mismatch"); return }
                            if snapshot.isDelta == true, let removed = snapshot.removed, !removed.isEmpty {
                                let deleted = Set(removed)
                                cache.mergeContacts(cache.contacts.filter { !deleted.contains($0.id) } + snapshot.items, scope: account, complete: true)
                            } else {
                                cache.mergeContacts(snapshot.items, scope: account, complete: snapshot.isDelta != true && !self.nativeOnly)
                            }
                            if self.contacts != cache.contacts { self.contacts = cache.contacts }
                            self.loginRequired = false; self.loading = false; self.readyForSend = true
                            if !self.sending { self.message = self.contacts.isEmpty ? "官网暂无可读取的分享联系人" : "选择朋友转发当前作品" }
                            if let revision = snapshot.revision {
                                _ = try? await web.callAsyncJavaScript("return window.__ddNativeForward.ack(revision);", arguments: ["revision": revision], contentWorld: .page)
                            }
                            guard !Task.isCancelled, self.navigationGeneration == generation, self.accountScope == account, self.expectedID == work else { return }
                            self.captchaAsked = false
                            if !self.pickerReady { self.applyPicker() }
                            DYLiveModel.log("DDFORWARD native-contacts=\(self.contacts.count) groups=\(self.contacts.filter { $0.kind == 2 }.count) changed=\(snapshot.items.count) webGroups=\(snapshot.items.filter { $0.kind == 2 }.count) removed=\(snapshot.removed?.count ?? 0)")
                            return
                        }
                    } else {
                        self.loading = false
                        self.message = state == "login" ? "请先在下方登录抖音，再选择朋友" : "使用抖音官方分享面板；请核对朋友后再发送"
                        DYLiveModel.log("DDFORWARD panel=\(state)")
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled, let self, self.navigationGeneration == generation, self.accountScope == account, self.expectedID == work else { return }
            if let diag2 = try? await self.web?.evaluateJavaScript("JSON.stringify({ready:document.readyState,title:document.title.slice(0,30),n:document.querySelectorAll('[data-e2e]').length,scripts:document.scripts.length,bodyLen:document.body?document.body.innerHTML.length:-1,text:document.body?document.body.innerText.slice(0,120):'',vw:innerWidth,vh:innerHeight,vis:document.visibilityState})") as? String {
                DYLiveModel.log("DDFORWARD page=\(diag2) webFrame=\(Int(self.web?.frame.width ?? -1))x\(Int(self.web?.frame.height ?? -1)) inWindow=\(self.web?.window != nil) loading=\(self.web?.isLoading ?? false)")
            }
            if let diag = try? await self.web?.evaluateJavaScript("JSON.stringify({path:location.pathname,entries:[...document.querySelectorAll('[data-e2e]')].map(e=>e.getAttribute('data-e2e')).filter(s=>/share/.test(s)),props:(()=>{const e=document.querySelector('[data-e2e=video-player-share]');const k=e&&Object.keys(e).find(k=>k.startsWith('__reactProps'));return k?Object.keys(e[k]):[]})(),panel:!!document.querySelector('[data-e2e=video-share-container]')})") as? String {
                DYLiveModel.log("DDFORWARD diag=\(diag)")
            }
            guard !Task.isCancelled, self.navigationGeneration == generation, self.accountScope == account else { return }
            self.loading = false; self.readyForSend = false; self.bridgeFailed = true
            self.message = self.nativeOnly ? (self.contacts.isEmpty ? "朋友同步暂未就绪，请稍后重试" : "已显示朋友缓存，后台同步暂未完成") : "暂未打开官网分享面板，可点“完整官网”手动打开"
            DYLiveModel.log("DDFORWARD panel=unavailable")
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, ["http", "https", "about", "blob", "data"].contains(url.scheme?.lowercased() ?? "") else {
            decisionHandler(.cancel); return
        }
        decisionHandler(WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url,
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") { webView.load(URLRequest(url: url)) }
        return nil
    }

    /// Discover the same loaded adapter and text builder used by the website.
    /// Module identifiers change between deployments; ambiguous shapes fail closed.
    static let officialRuntimeJS = #"""
    (() => {
      if (window.__ddOfficialIM) return;
      let runtime;
      window.__ddOfficialIM = () => {
        try {
          if (!runtime) {
            const chunks = window.webpackChunkdouyin_web;
            if (!Array.isArray(chunks)) return null;
            chunks.push([['dd-forward-' + Date.now()], {}, loader => { runtime = loader; }]);
          }
          if (!runtime?.m) return null;
          const modules = Object.entries(runtime.m);
          const adapterModules = modules.filter(([, factory]) => {
            const source = String(factory);
            return source.includes('"getConversationByIdWithOnlineAsync"') && source.includes('"sendMessage"') && source.includes('"openConversation"');
          });
          if (adapterModules.length !== 1) return null;
          const adapter = Object.values(runtime(adapterModules[0][0])).find(value =>
            typeof value?.sendMessage === 'function' && typeof value?.openConversation === 'function' &&
            typeof value?.getConversationByIdWithOnlineAsync === 'function');
          if (!adapter) return null;
          const builderModules = modules.filter(([, factory]) => {
            const source = String(factory);
            return source.includes('mention_users') && source.includes('textExtra') && source.includes('AWEME_TEXT') && source.includes('referenceHint');
          });
          const builders = builderModules.flatMap(([id]) => Object.values(runtime(id))).filter(value =>
            typeof value === 'function' && String(value).includes('mention_users') && String(value).includes('textExtra') && String(value).includes('AWEME_TEXT'));
          return {adapter, buildText: builders.length === 1 ? builders[0] : null};
        } catch (_) { return null; }
      };
    })();
    """#

    /// 原生层只读官网联系人；发送复用官网ShareeList.confirmSharee及其业务回执。
    static let nativeBridgeJS = officialRuntimeJS + #"""
    (() => {
      const identifier = value => {
        if (typeof value === 'number' && !Number.isSafeInteger(value)) return null;
        if (typeof value === 'string' || typeof value === 'number' || typeof value === 'bigint') return String(value);
        return null;
      };
      const kind = user => user.type === 2 || user.type === 'group' ? 2 : 1;
      const key = user => { const id = identifier(user.uid); return id ? kind(user) + '|' + id : null; };
      function inspect(expected) {
        if (location.hostname !== 'www.douyin.com' || location.pathname.replace(/\/$/, '') !== '/video/' + expected) return {state: 'wrong-work'};
        const panel = document.querySelector('[data-e2e="video-share-container"]');
        if (!panel) return {state: 'not-ready'};
        if (/登录后分享|扫码登录|登录其他账号/.test(panel.textContent || '')) return {state: 'login'};
        const fiberKey = Object.keys(panel).find(k => k.startsWith('__reactFiber') || k.startsWith('__reactInternalInstance'));
        let root = fiberKey && panel[fiberKey];
        if (root) {
          let top = root, depth = 0;
          while (top.return && depth++ < 100) top = top.return;
          if (top.stateNode?.current && top.stateNode.current !== top && root.alternate) root = root.alternate;
        }
        const stack = root ? [root] : [], seen = new Set();
        let store = null, list = null, confirm = null;
        while (stack.length && seen.size < 5000) {
          const node = stack.pop(); if (!node || seen.has(node)) continue; seen.add(node);
          const p = node.memoizedProps || {};
          if (p.shareStore && p.shareStore.awemeInfo) store = p.shareStore;
          if (Array.isArray(p.value?.mixedList)) list = p.value.mixedList;
          // ShareeList给行组件的同名包装会吞掉第四参；只选拥有业务回执的列表层。
          if (typeof p.confirmSharee === 'function' && typeof p.closeBoard === 'function' &&
              typeof p.handleShareSuccess === 'function' && typeof p.handleShareError === 'function') confirm = p.confirmSharee;
          if (node.child) stack.push(node.child);
          if (node !== root && node.sibling) stack.push(node.sibling);
        }
        if (!store || !list || !confirm) return {state: 'not-ready'};
        if (identifier(store.awemeInfo.awemeId) !== expected) return {state: 'wrong-work'};
        return {state: list.length ? 'ready' : 'empty', store, list, confirm};
      }
      let peopleBaseline = new Map(), peopleHasBaseline = false, peopleSequence = 0, peoplePending = null;
      const peopleNonce = Date.now() + '-' + Math.random();
      window.__ddNativeForward = {
        read(expected, incremental = false) {
          const snapshot = inspect(expected), items = [], seen = new Set();
          for (const user of snapshot.list || []) {
            const id = key(user), name = user.remark_name || user.nickname;
            if (!id || seen.has(id) || typeof name !== 'string' || !name.trim()) continue;
            seen.add(id);
            const avatar = user.avatar_thumb?.url_list?.[0];
            items.push({id, name, avatar: typeof avatar === 'string' ? avatar : null, kind: kind(user), secUid: typeof user.sec_uid === 'string' ? user.sec_uid : null});
          }
          if (!incremental || !['ready','empty'].includes(snapshot.state)) return {state: snapshot.state, items};
          const current = new Map(items.map(row => [row.id, JSON.stringify(row)]));
          const changed = peopleHasBaseline ? items.filter(row => peopleBaseline.get(row.id) !== current.get(row.id)) : items;
          const removed = peopleHasBaseline ? [...peopleBaseline.keys()].filter(id => !current.has(id)) : [];
          const revision = peopleNonce + ':' + (++peopleSequence);
          peoplePending = {revision, rows: current};
          return {state: snapshot.state, items: changed, removed, isDelta: peopleHasBaseline, revision};
        },
        ack(revision) {
          if (!peoplePending || peoplePending.revision !== revision) return false;
          peopleBaseline = peoplePending.rows; peopleHasBaseline = true; peoplePending = null;
          return true;
        },
        async send(expected, recipient, note = '') {
          let snapshot = inspect(expected), user = null;
          for (let attempt = 0; attempt < 40; attempt++) {
            if (snapshot.state === 'ready') user = snapshot.list.find(row => key(row) === recipient) || null;
            if (user || !['ready', 'not-ready', 'empty'].includes(snapshot.state)) break;
            await new Promise(resolve => setTimeout(resolve, 200));
            snapshot = inspect(expected);
          }
          if (snapshot.state !== 'ready') return {state: snapshot.state};
          if (!user) return {state: 'missing-recipient'};
          if (typeof note !== 'string') return {state: 'note-unavailable'};
          const hasNote = !!note.trim(), official = hasNote ? window.__ddOfficialIM?.() : null;
          let textMessage;
          if (hasNote) {
            if (!official?.buildText) return {state: 'note-unavailable'};
            try { textMessage = official.buildText({text: note}); } catch (_) { return {state: 'note-unavailable'}; }
            try {
              if (!textMessage || JSON.parse(textMessage.content).text !== note) return {state: 'note-unavailable'};
            } catch (_) { return {state: 'note-unavailable'}; }
          }
          const videoResult = await new Promise(resolve => {
            let complete = false;
            const started = Date.now();
            const finish = (state, source) => {
              if (complete) return;
              complete = true; clearTimeout(timer);
              resolve({state, source, elapsed_ms: String(Date.now() - started)});
            };
            const timer = setTimeout(() => finish('unconfirmed', 'timeout'), 20000);
            try {
              const pending = snapshot.confirm(user, kind(user) === 2 ? 'group' : 'user', snapshot.list,
                response => finish(response?.success === true ? 'sent' : response?.success === false ? 'rejected' : 'unconfirmed', 'callback'));
              // 精确列表层的第四参由官方afterSend/onSendFinished调用，兼容新旧SDK。
              // Promise完成只代表函数返回，不是发送成功。
              Promise.resolve(pending).catch(() => finish('unconfirmed', 'exception'));
            } catch (e) { finish('unconfirmed', 'exception'); }
          });
          if (videoResult.state !== 'sent' || !hasNote) return videoResult;
          // Optional note follows the confirmed video via the same official IM
          // adapter. Never repeat the video if the note fails or times out.
          return await new Promise(resolve => {
            let complete = false;
            const finish = (state, source) => {
              if (complete) return;
              complete = true; clearTimeout(timer); resolve({state, source});
            };
            const timer = setTimeout(() => finish('note-unconfirmed', 'timeout'), 20000);
            try {
              const target = kind(user) === 2 ? {conversationId: identifier(user.uid)} : {uid: identifier(user.uid)};
              const pending = official.adapter.sendMessage({...target, conversationType: kind(user), messageInfo: textMessage,
                options: {enter_method: 'share_board', beforeSend: () => {}, afterSend: result => {
                  const success = result?.[0]?.[0]?.res?.success;
                  finish(success === true ? 'sent' : success === false ? 'note-rejected' : 'note-unconfirmed', 'callback');
                }}});
              Promise.resolve(pending).catch(() => finish('note-unconfirmed', 'exception'));
            } catch (_) { finish('note-unconfirmed', 'exception'); }
          });
        }
      };
    })()
    """#

    static let pickerJS = #"""
    (() => {
      if (window.__ddPicker) return;
      const post = (k, extra) => { try { window.webkit.messageHandlers.ddPick.postMessage(JSON.stringify(Object.assign({k}, extra || {}))); } catch (_) {} };
      let cfg = null, pending = null, timer = null, query = '', press = null;
      const css = c => `
        html, body { background: transparent !important; overflow: hidden !important; }
        body * { visibility: hidden !important; }
        [data-dd-panel], [data-dd-panel] * { visibility: visible !important; }
        [data-dd-panel] [data-dd-hide] { display: none !important; }
        [data-dd-panel] { position: fixed !important; inset: auto !important; left: 0 !important; top: 0 !important; width: 100vw !important; height: ${c.h}px !important; min-height: 0 !important; background: transparent !important; overflow: hidden !important; z-index: 2147483001 !important; transform: none !important; margin: 0 !important; padding: 0 !important; }
        [data-dd-panel] [data-dd-anc] { position: static !important; transform: none !important; margin: 0 !important; padding: 0 !important; width: 100% !important; height: auto !important; min-height: 0 !important; max-height: none !important; background: transparent !important; border: 0 !important; box-shadow: none !important; overflow: visible !important; display: block !important; }
        [data-dd-panel] [data-dd-list] { display: flex !important; flex-direction: row !important; align-items: flex-start !important; gap: ${c.gap}px !important; overflow-x: auto !important; overflow-y: hidden !important; width: 100vw !important; height: 20000px !important; max-height: none !important; margin: 0 !important; padding: 0 ${c.inset}px !important; box-sizing: border-box !important; background: transparent !important; scrollbar-width: none !important; }
        [data-dd-list]::-webkit-scrollbar { display: none !important; }
        [data-dd-panel] [data-dd-cell], [data-dd-panel] [data-dd-row], [data-dd-panel] [data-dd-list] { position: relative !important; top: auto !important; left: auto !important; right: auto !important; bottom: auto !important; transform: none !important; }
        [data-dd-panel] [data-dd-cell][data-dd-off] { display: none !important; }
        [data-dd-panel] [data-dd-cell] { flex: 0 0 ${c.w}px !important; width: ${c.w}px !important; height: auto !important; margin: 0 !important; padding: 0 !important; display: block !important; background: transparent !important; }
        [data-dd-panel] [data-dd-row] { position: relative !important; display: flex !important; flex-direction: column !important; align-items: center !important; gap: ${c.gap}px !important; width: ${c.w}px !important; height: auto !important; margin: 0 !important; padding: 0 !important; background: transparent !important; }
        [data-dd-panel] [data-dd-avw] { width: ${c.av}px !important; height: ${c.av}px !important; flex: none !important; margin: 0 !important; padding: 0 !important; border-radius: 50% !important; overflow: hidden !important; background: ${c.fill} !important; }
        [data-dd-panel] [data-dd-av] { width: ${c.av}px !important; height: ${c.av}px !important; margin: 0 !important; border-radius: 50% !important; object-fit: cover !important; display: block !important; }
        [data-dd-panel] [data-dd-namew], [data-dd-panel] [data-dd-namew] * { width: ${c.w}px !important; height: auto !important; margin: 0 !important; padding: 0 !important; display: block !important; text-align: center !important; background: transparent !important; }
        [data-dd-panel] [data-dd-name] { font: ${c.font}px/1.3 -apple-system, system-ui, "PingFang SC", sans-serif !important; color: ${c.color} !important; white-space: normal !important; word-break: break-all !important; overflow: hidden !important; display: -webkit-box !important; -webkit-line-clamp: 2 !important; -webkit-box-orient: vertical !important; }
        [data-dd-panel] [data-dd-hit] { position: absolute !important; left: 0 !important; top: 0 !important; width: 100% !important; height: 100% !important; margin: 0 !important; padding: 0 !important; border: 0 !important; border-radius: 0 !important; opacity: 0.011 !important; z-index: 3 !important; }
      `;
      const panelSelector = '[data-e2e="video-share-container"]';
      const position = cell => Math.round(Number(/translateY\((-?[\d.]+)px\)/.exec(cell?.getAttribute('style') || '')?.[1] || 0));
      let sampledPanel = null, signature = '', firstRowsAt = null, changedAt = 0, revision = 0;
      const rosterStable = (panel, hits) => {
        const now = performance.now();
        if (sampledPanel !== panel || !hits.length) {
          if (sampledPanel !== panel || signature) revision++;
          sampledPanel = panel;
          signature = '';
          firstRowsAt = null;
        }
        if (!hits.length) return false;
        firstRowsAt ??= now;
        const next = JSON.stringify(hits.map(h => [h.getAttribute('data-userid'), position(h.parentElement?.parentElement)]));
        if (next !== signature) { signature = next; changedAt = now; revision++; }
        // 首批联系人不是完整列表；后续插入或重排时也暂不接收点击。
        return now - firstRowsAt >= 2000 && now - changedAt >= 700;
      };
      const tag = () => {
        const panel = document.querySelector(panelSelector);
        const hits = panel ? [...panel.querySelectorAll('[data-userid]')] : [];
        const stable = rosterStable(panel, hits);
        if (!panel) return 0;
        if (!hits.length) { post('count', {text: '0'}); return 0; }
        for (const a of ['data-dd-list','data-dd-cell','data-dd-hide','data-dd-anc','data-dd-row','data-dd-avw','data-dd-av','data-dd-namew','data-dd-name','data-dd-hit','data-dd-off'])
          for (const el of panel.querySelectorAll('[' + a + ']')) el.removeAttribute(a);
        const list = hits[0].parentElement && hits[0].parentElement.parentElement && hits[0].parentElement.parentElement.parentElement;
        if (!list || !panel.contains(list)) return 0;
        panel.setAttribute('data-dd-panel', '');
        list.setAttribute('data-dd-list', '');
        let shown = 0;
        for (const c of list.children) {
          if (!c.querySelector('[data-userid]')) { c.setAttribute('data-dd-hide', ''); continue; }
          c.setAttribute('data-dd-cell', '');
          const ord = String(position(c));
          if (c.style.order !== ord) c.style.order = ord;
          const nm = (c.textContent || '').replace(/分享$/, '');
          if (query && !nm.toLowerCase().includes(query.toLowerCase())) c.setAttribute('data-dd-off', ''); else { c.removeAttribute('data-dd-off'); shown++; }
        }
        for (let n = list; n && n !== panel; n = n.parentElement) {
          if (n !== list) n.setAttribute('data-dd-anc', '');
          const p = n.parentElement; if (!p) break;
          for (const s of p.children) if (s !== n) s.setAttribute('data-dd-hide', '');
        }
        for (const h of hits) {
          h.setAttribute('data-dd-hit', '');
          const row = h.parentElement; row.setAttribute('data-dd-row', '');
          const img = row.querySelector('img');
          if (img) { img.setAttribute('data-dd-av', ''); img.parentElement.setAttribute('data-dd-avw', ''); }
          for (const c of row.children) {
            if (c === h || (img && c.contains(img))) continue;
            c.setAttribute('data-dd-namew', '');
            const sp = c.querySelector('span'); if (sp) sp.setAttribute('data-dd-name', '');
            for (const sub of c.querySelectorAll('div')) if (!sub.querySelector('span')) sub.setAttribute('data-dd-hide', '');
          }
        }
        post('count', {text: String(shown), total: String(hits.length)});
        return stable ? Math.max(shown, 1) : 0;
      };
      const rosterObserver = new MutationObserver(ms => {
        const panel = document.querySelector(panelSelector);
        if (panel === sampledPanel && (!panel || !ms.some(m => panel.contains(m.target)))) return;
        // 即使尚未重新布置面板，也先作废旧布局上的按压。
        rosterStable(panel, panel ? [...panel.querySelectorAll('[data-userid]')] : []);
        clearTimeout(timer); timer = setTimeout(tag, 80);
      });
      window.__ddPicker = {
        search(q) {
          query = String(q || '').trim();
          const list = document.querySelector('[data-dd-list]');
          if (list) list.scrollLeft = 0;
          tag();
          return true;
        },
        apply(c) {
          if (!cfg) rosterObserver.observe(document.documentElement, {childList: true, subtree: true, attributes: true, attributeFilter: ['style', 'data-userid', 'data-e2e']});
          cfg = c;
          let style = document.getElementById('dd-forward-row');
          if (!style) { style = document.createElement('style'); style.id = 'dd-forward-row'; }
          style.textContent = css(c);
          document.head.appendChild(style);
          lock();
          if (document.activeElement && document.activeElement !== document.body && document.activeElement.blur) document.activeElement.blur();
          const n = tag();
          return n;
        }
      };
      const lock = () => {
        for (const el of document.querySelectorAll('input, textarea, [contenteditable]')) {
          if (el.__ddLocked) continue;
          el.__ddLocked = true;
          el.setAttribute('tabindex', '-1');
          el.setAttribute('inputmode', 'none');
          el.focus = function() {};
        }
      };
      document.addEventListener('focusin', e => {
        if (!cfg) return;
        const t = e.target;
        post('focus', {text: (t && t.tagName ? t.tagName.toLowerCase() : '?') + (t && t.getAttribute && t.getAttribute('placeholder') ? ':' + t.getAttribute('placeholder') : '')});
        lock();
        if (t && t.blur) setTimeout(() => t.blur(), 0);
      }, true);
      document.addEventListener('pointerdown', e => {
        if (!cfg || !e.isPrimary) return;
        const hit = e.target?.closest?.('[data-userid]');
        const panel = hit?.closest(panelSelector);
        press = panel ? {
          stable: rosterStable(panel, [...panel.querySelectorAll('[data-userid]')]),
          uid: hit.getAttribute('data-userid'), revision
        } : null;
      }, true);
      document.addEventListener('pointercancel', () => { if (press) press.stable = false; }, true);
      document.addEventListener('click', e => {
        const hit = e.target?.closest?.('[data-userid]');
        const panel = cfg && hit?.closest(panelSelector);
        const activation = press;
        press = null;
        if (!panel) return;
        // 同步检查当前 DOM，连尚未被观察器标记的新按钮也要拦住。
        const stable = rosterStable(panel, [...panel.querySelectorAll('[data-userid]')]);
        const uid = hit.getAttribute('data-userid');
        const samePress = activation?.stable && activation.uid === uid && activation.revision === revision;
        if (!stable || !uid || hit.getAttribute('data-dd-hit') === null ||
            ((activation || e.detail > 0) && !samePress)) {
          e.preventDefault();
          e.stopImmediatePropagation();
          return;
        }
        const row = hit.closest('[data-dd-row]');
        const name = ((row && row.querySelector('[data-dd-name]')) || {}).textContent || '';
        pending = Date.now();
        post('tap', {uid, name: name.trim(), trusted: e.isTrusted});
      }, true);
      const seen = t => { if (!pending || Date.now() - pending > 15000) return; t = (t || '').trim(); if (t && t.length <= 30) post('text', {text: t}); };
      new MutationObserver(ms => {
        if (!pending || Date.now() - pending > 15000) return;
        for (const m of ms) {
          if (m.type === 'characterData') seen(m.target.textContent);
          for (const n of m.addedNodes) seen(n.nodeType === 3 ? n.textContent : (n.innerText || n.textContent));
        }
      }).observe(document.documentElement, {childList: true, subtree: true, characterData: true});
    })();
    """#

    /// 仅触发官网分享入口的 hover，不点击朋友或发送按钮，也不把打开面板当成发送成功。
    static let openPanelJS = #"""
    (() => {
      const result = state => JSON.stringify({state});
      if (location.hostname !== 'www.douyin.com' || !/^\/video\/\d+\/?$/.test(location.pathname)) return result('wrong-page');
      const entry = document.querySelector('[data-e2e="video-share-icon-container"]') || document.querySelector('[data-e2e="video-player-share"]');
      if (!entry) return result('loading');
      let panel = document.querySelector('[data-e2e="video-share-container"]');
      if (!panel || !panel.textContent.trim()) {
        for (let node = entry, depth = 0; node && depth < 5; node = node.parentElement, depth++) {
          const key = Object.keys(node).find(k => k.startsWith('__reactProps'));
          const hover = key && node[key] && node[key].onMouseEnter;
          if (typeof hover !== 'function') continue;
          hover({currentTarget: node, target: entry, preventDefault(){}, stopPropagation(){}});
          return result('loading');
        }
        return result('loading');
      }
      if (!document.getElementById('dd-forward-focus')) {
        const style = document.createElement('style'); style.id = 'dd-forward-focus';
        style.textContent = `
          body { margin: 0 !important; overflow: hidden !important; }
          body * { visibility: hidden !important; }
          [data-dd-forward-ancestor] { transform: none !important; filter: none !important; overflow: visible !important; contain: none !important; }
          [data-e2e="video-share-container"], [data-e2e="video-share-container"] * { visibility: visible !important; }
          [data-e2e="video-share-container"] { position: fixed !important; inset: 0 !important; width: 100vw !important; height: 100vh !important; z-index: 2147483000 !important; overflow: auto !important; }
          [data-e2e="video-share-container"] > div { display: flex !important; width: 100% !important; max-width: 100% !important; min-width: 0 !important; min-height: 100% !important; box-sizing: border-box !important; }
        `;
        document.head.appendChild(style);
        for (let n = panel.parentElement; n && n !== document.body; n = n.parentElement) {
          n.setAttribute('data-dd-forward-ancestor', '');
        }
      }
      const text = panel.textContent || '';
      return result(/登录后分享|扫码登录|登录其他账号/.test(text) ? 'login' : 'ready');
    })()
    """#
}

private final class DYForwardPickProxy: NSObject, WKScriptMessageHandler {
    weak var model: DYForwardWebModel?
    init(model: DYForwardWebModel) { self.model = model }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? String, body.count < 2000 else { return }
        Task { @MainActor [weak self] in self?.model?.pickEvent(body) }
    }
}

struct DYForwardWebContainer: UIViewRepresentable {
    @ObservedObject var model: DYForwardWebModel
    let url: URL
    func makeUIView(context: Context) -> WKWebView {
        // 复用上次打开时的只读官网上下文：朋友数据与安全SDK都不必重新加载。
        if let existing = model.retainedWeb {
            model.web = existing
            existing.navigationDelegate = model; existing.uiDelegate = model
            if model.sending { return existing }
            if existing.url?.lastPathComponent != url.lastPathComponent {
                model.expectedID = url.lastPathComponent
                existing.load(URLRequest(url: url))
            } else {
                model.warmPanel()
            }
            return existing
        }
        let web = Self.makeWeb(model: model)
        model.expectedID = url.lastPathComponent
        #if DEBUG && targetEnvironment(simulator)
        if DYForwardWebModel.pickerFixture, let path = Bundle.main.path(forResource: "dd-picker-fixture", ofType: "html") ?? ProcessInfo.processInfo.environment["DOUDUO_PICKER_FIXTURE_FILE"],
           let html = try? String(contentsOfFile: path, encoding: .utf8) {
            web.loadHTMLString(html, baseURL: url)
            model.retainedWeb = web
            return web
        }
        #endif
        web.load(URLRequest(url: url))
        model.retainedWeb = web
        return web
    }
    /// 建一个转发用的只读官网 WKWebView（面板和后台预热共用同一套脚本）
    static func makeWeb(model: DYForwardWebModel) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.userContentController.addUserScript(WKUserScript(source: DYForwardWebModel.nativeBridgeJS,
                                                               injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.userContentController.addUserScript(WKUserScript(source: #"""
        (() => {
          const media = HTMLMediaElement.prototype;
          media.play = function(){ this.muted = true; try { this.pause() } catch(e){} return Promise.resolve() };
          const fix = () => {
            let meta = document.querySelector('meta[name=viewport]');
            if (!meta && document.head) { meta = document.createElement('meta'); meta.name = 'viewport'; document.head.appendChild(meta) }
            if (meta) meta.content = 'width=device-width,initial-scale=1,maximum-scale=1,viewport-fit=cover';
          };
          document.addEventListener('DOMContentLoaded', fix); fix();
        })()
        """#, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        DYLogoutBlock.install(in: config)
        DYKeyStateProbe.install(in: config, tag: "forward")
        config.userContentController.addUserScript(WKUserScript(source: DYForwardWebModel.pickerJS,
                                                               injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.userContentController.add(DYForwardPickProxy(model: model), name: "ddPick")
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.customUserAgent = DouyinWeb.userAgent
        web.navigationDelegate = model; web.uiDelegate = model; model.web = web
        #if DEBUG
        web.isInspectable = true
        #endif
        return web
    }
    /// 面板关了网页别脱离窗口：脱离窗口后官网会当成页面失焦，把分享浮层里的朋友清空，下次打开就是一排空白
    static func dismantleUIView(_ web: WKWebView, coordinator: ()) {
        DispatchQueue.main.async { DYForwardWebModel.park(web) }
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        if !model.sending, uiView.url?.lastPathComponent != url.lastPathComponent, model.expectedID != url.lastPathComponent {
            model.expectedID = url.lastPathComponent
            uiView.load(URLRequest(url: url))
        }
    }
}

private struct DYMessagePlay: Identifiable {
    let id = UUID()
    let item: DYAweme
    var focus: DYCommentFocus? = nil
    var items: [DYAweme] = []
    var start: Int = 0
}

private struct DYChatWorkPlayer: View {
    let bridge: DouyinBridge
    let play: DYMessagePlay
    @ObservedObject var chat: DYNativeChatModel
    @State private var playback: DYListPlayback
    @State private var resolved: Set<String>
    @State private var failed: Set<String> = []
    @State private var toast: String?

    init(bridge: DouyinBridge, play: DYMessagePlay, chat: DYNativeChatModel) {
        self.bridge = bridge
        self.play = play
        self.chat = chat
        _playback = State(initialValue: DYListPlayback(items: play.items, start: play.start))
        _resolved = State(initialValue: Set(play.items.filter { $0.play != nil || !$0.images.isEmpty }.map(\.id)))
    }

    var body: some View {
        ZStack(alignment: .top) {
            DYListPlayer(bridge: bridge, title: "聊天视频", playback: playback,
                         loadOlder: { await loadOlderCards() },
                         onAuthor: { _ in }, hardStopOnDismiss: true, presentsAuthor: true)
            if let toast {
                Text(toast).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.62)))
                    .padding(.top, 60)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: playback.currentID) { _, new in
            if let new { resolveAround(new) }
        }
        .onAppear { if let id = playback.currentID { resolveAround(id) } }
    }

    @MainActor private func resolveAround(_ id: String) {
        guard let i = playback.items.firstIndex(where: { $0.id == id }) else { return }
        for j in max(0, i - 1)...min(playback.items.count - 1, i + 1) {
            resolve(playback.items[j].id)
        }
    }

    @MainActor private func resolve(_ id: String) {
        guard !resolved.contains(id), !failed.contains(id) else { return }
        resolved.insert(id)
        Task {
            do {
                let item = try await bridge.awemeDetail(id)
                if let i = playback.items.firstIndex(where: { $0.id == id }) { playback.items[i] = item }
            } catch {
                resolved.remove(id)
                failed.insert(id)
                if playback.currentID == id { showToast("视频不可用") }
                DYLiveModel.log("DDMSGVIDEO resolve fail \(id): \(error.localizedDescription)")
            }
        }
    }

    @MainActor private func loadOlderCards() async -> [DYAweme] {
        let known = Set(playback.items.map(\.id))
        await chat.loadOlder()
        return chat.sharedWorkCards.filter { !known.contains($0.id) }
    }

    @MainActor private func showToast(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(for: .seconds(2))
            if toast == text { toast = nil }
        }
    }
}

extension DYMessagesScreen {
    /// 顶栏红点用的未读合计。700 有数用 700，否则加总。
    static func badge(_ groups: [DYNoticeCount]) -> Int {
        if let all = groups.first(where: { $0.group == DYNoticeGroup.all.rawValue }) { return all.count }
        return groups.reduce(0) { $0 + $1.count }
    }
}

private struct DYForwardActionKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}
private extension EnvironmentValues {
    var dyForwardAction: (() -> Void)? {
        get { self[DYForwardActionKey.self] }
        set { self[DYForwardActionKey.self] = newValue }
    }
}

private struct DYForwardBubbleHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// 概念简洁的转发对话框：透明全屏层里画对话框，不要系统的上滑转场（对话框自己从分享键弹出来）
struct DYForwardBubblePresentation: ViewModifier {
    let item: DYAweme
    @Binding var isPresented: Bool
    let anchor: CGRect
    var fromOfflineLibrary = false
    var onlineActionsAllowed = true
    /// 不走 fullScreenCover：关掉的转场没走完又被点开时，系统会留下一层看不见的弹窗把所有点按吃掉（「退不出来」）。
    /// 直接叠在视频页上，开关就是一个状态，没有弹窗栈
    func body(content: Content) -> some View {
        content.overlay {
            if isPresented {
                DYForwardScreen(item: item, fromOfflineLibrary: fromOfflineLibrary, onlineActionsAllowed: onlineActionsAllowed,
                                bubbleAnchor: anchor, onBubbleClose: { Self.set($isPresented, false) })
                    .environment(\.colorScheme, .dark)
                    .ignoresSafeArea()
                    .onAppear { DYLiveModel.log("DDFORWARD bubble shown") }
                    .onDisappear { DYLiveModel.log("DDFORWARD bubble gone") }
            }
        }
    }
    /// 不带转场地开 / 关
    static func set(_ binding: Binding<Bool>, _ value: Bool) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { binding.wrappedValue = value }
    }
}

/// 状态挂在稳定的菜单外层，而不是会随原生菜单关闭而销毁的条目里。
struct DYForwardPresentation: ViewModifier {
    let item: DYAweme
    var fromOfflineLibrary = false
    var onVisibilityChanged: ((Bool) -> Void)? = nil
    @State private var showing = false
    func body(content: Content) -> some View {
        content.environment(\.dyForwardAction, { showing = true })
            .onChange(of: showing) { _, visible in onVisibilityChanged?(visible) }
            .fullScreenCover(isPresented: $showing) {
                DYForwardScreen(item: item, fromOfflineLibrary: fromOfflineLibrary).presentationBackground(.clear)
            }
    }
}

struct DYForwardMenu: View {
    let item: DYAweme
    let bridge: DouyinBridge?
    let foreground: Color
    @Environment(\.dyForwardAction) private var showFriends
    var body: some View {
        Button { showFriends?() } label: {
            Label("转发", systemImage: "arrowshape.turn.up.right")
        }
        .disabled(showFriends == nil)
        .accessibilityIdentifier("douyin.forward.menu")
    }
}

/// 诊断：从首页点「消息」到信息页出现在屏幕上用了多久（DDMSGOPEN tap→appear）
@MainActor enum DYMessageOpenProbe {
    private static var tapAt: CFTimeInterval = 0
    private static var builtAt: CFTimeInterval = 0
    static func tapped() { tapAt = CACurrentMediaTime(); builtAt = 0 }
    /// body 第一次被算的时刻（在动画开始前）：tap→built 就是我们自己的准备成本
    static func built() { if tapAt > 0, builtAt == 0 { builtAt = CACurrentMediaTime() } }
    static func appeared() {
        guard tapAt > 0 else { return }
        let b = builtAt > 0 ? Int((builtAt - tapAt) * 1000) : -1
        DYLiveModel.log("DDMSGOPEN tap→built=\(b)ms tap→appear=\(Int((CACurrentMediaTime() - tapAt) * 1000))ms")
        tapAt = 0
    }
}

/// 常驻聊天网页里的视频、语音：离开会话或关掉信息页时一律停掉（网页自己放的视频不归原生播放器管）。
@MainActor enum DYChatMedia {
    static let pauseJS = "document.querySelectorAll('video,audio').forEach(m=>{try{m.pause()}catch(e){}});true"
    static func silence(_ web: WKWebView?, reason: String) {
        guard let web else { return }
        web.pauseAllMediaPlayback { }
        web.evaluateJavaScript(pauseJS) { _, _ in }
        DYLiveModel.log("DDCHATMEDIA pause reason=\(reason)")
    }
}

/// 当前窗口是否处于分屏（窗口比整块屏幕窄）。只用来决定信息/我的页侧栏放哪边。
enum DYWindowSplit {
    @MainActor static var isSplit: Bool {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else { return false }
        return window.bounds.width < scene.screen.bounds.width - 1
    }
}

/// 分享「更多」里的搜索框：UIKit UITextField，出现后主动 becomeFirstResponder（弹键盘），点它也一定能编辑。
/// 每一步都记日志（DDFWDSEARCH），万一还不出键盘能看出卡在哪。
struct DYForwardSearchField: UIViewRepresentable {
    @Binding var text: String
    var autoFocus = false
    var placeholder = "搜索"

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> UITextField {
        let f = UITextField()
        f.placeholder = placeholder
        f.borderStyle = .none
        f.clearButtonMode = .never
        f.returnKeyType = .search
        f.autocapitalizationType = .none
        f.autocorrectionType = .no
        f.font = .preferredFont(forTextStyle: .body)
        f.delegate = context.coordinator
        f.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if autoFocus {
            // 弹窗动画结束后再要焦点，过早要会被系统拒绝
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak f] in
                guard let f else { return }
                let ok = f.becomeFirstResponder()
                DYLiveModel.log("DDFWDSEARCH auto-focus ok=\(ok) window=\(f.window != nil)")
            }
        }
        return f
    }

    func updateUIView(_ f: UITextField, context: Context) {
        if f.text != text { f.text = text }
    }

    /// 页面关掉/点了「发送」：允许收键盘
    static func dismantleUIView(_ f: UITextField, coordinator: Coordinator) {
        coordinator.allowEnd = true
        f.resignFirstResponder()
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ f: UITextField) {
            guard f.markedTextRange == nil else { return }
            text.wrappedValue = f.text ?? ""
        }
        /// 只有用户自己收键盘（点键盘上的搜索/回车、点「发送」、关页）才放焦点。
        /// 真机日志：焦点给上后 1 秒内就被别处抢走、反复如此（后台还挂着官方分享网页、推荐流在刷），键盘根本出不来。
        var allowEnd = false
        func textFieldDidBeginEditing(_ f: UITextField) { allowEnd = false; DYLiveModel.log("DDFWDSEARCH begin-editing") }
        func textFieldShouldEndEditing(_ f: UITextField) -> Bool {
            if allowEnd || f.window == nil { return true }
            // 被别处抢焦点：拒绝，并记下是谁想抢
            DispatchQueue.main.async {
                let thief = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .flatMap(\.windows).compactMap { $0.dyFirstResponderName }.first ?? "-"
                DYLiveModel.log("DDFWDSEARCH refused-steal by=\(thief)")
            }
            return false
        }
        func textFieldDidEndEditing(_ f: UITextField) { DYLiveModel.log("DDFWDSEARCH end-editing") }
        func textFieldShouldReturn(_ f: UITextField) -> Bool { allowEnd = true; f.resignFirstResponder(); return true }
    }
}

private extension UIView {
    /// 当前第一响应者的类名（排查谁抢了焦点）
    var dyFirstResponderName: String? {
        if isFirstResponder { return String(describing: type(of: self)) }
        for sub in subviews { if let n = sub.dyFirstResponderName { return n } }
        return nil
    }
}

@available(iOS 27.1, *)
private struct DYVerticalBarOnly<Content: View>: View {
    @Environment(\.toolbarVerticalEdge) private var edge
    @ViewBuilder var content: () -> Content
    var body: some View {
        if edge != nil { content() }
    }
}

@available(iOS 27.1, *)
private struct DYHorizontalBarOnly<Content: View>: View {
    @Environment(\.toolbarVerticalEdge) private var edge
    @ViewBuilder var content: () -> Content
    var body: some View {
        if edge == nil { content() }
    }
}

