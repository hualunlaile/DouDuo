// 抖多扩展功能：搜索 / 我的（喜欢·收藏·历史·稍后再看）/ 关注 / 作者主页 / 弹幕 / 楼中楼 / 保存到相册
// 全部接口都走隐藏签名页（DouyinBridge.call），和推荐流同一套签名，不逆向。
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 数据

extension DYAweme.Author: Identifiable { public var id: String { secUid ?? name } }

struct DYDanmaku: Identifiable, Decodable, Equatable {
    let id: String
    let text: String
    let offset: Double      // 秒
}
extension DYDanmaku {
    /// 合并分窗拉到的弹幕：按 id 去重，按时间排序
    static func merged(_ a: [DYDanmaku], _ b: [DYDanmaku]) -> [DYDanmaku] {
        var seen = Set<String>()
        var out: [DYDanmaku] = []
        for d in a + b where seen.insert(d.id).inserted { out.append(d) }
        return out.sorted { $0.offset < $1.offset }
    }
}

struct DYUser: Decodable, Equatable {
    let name: String
    let avatar: String?
    let signature: String
    let secUid: String
    let uid: String
    let followers: Int
    let following: Int
    let likes: Int
    let works: Int
    let ip: String?
    /// 仅「我的」页使用。作者页不读取，避免把别人的封面画进当前资料卡。
    let cover: String?
}

/// 评论表情（抖音官方表情包）
struct DYEmoji: Codable, Identifiable, Hashable {
    var id: String { displayName }
    let displayName: String      // 形如 [微笑]，发送时就发这个文本
    let url: String?             // CDN 图片（签名长期有效）
}
private struct DYEmojiResp: Decodable { let status: Int; let items: [DYEmoji] }

/// @ 面板里的人（关注的人）
struct DYFriend: Codable, Identifiable, Hashable {
    var id: String { secUid.isEmpty ? name : secUid }
    let name: String
    let avatar: String?
    let secUid: String
}
private struct DYFriendPage: Decodable { let status: Int; let items: [DYFriend]; let cursor: String; let hasMore: Bool }

/// 抖音热搜一条：pos 为空 = 置顶条
struct DYHot: Identifiable, Decodable, Equatable {
    var id: String { "\(pos ?? 0):\(word)" }
    let word: String
    let hot: Int
    let pos: Int?
}

struct DYSug: Identifiable, Decodable, Equatable {
    var id: String { word }
    let word: String
}

/// 「我的 · 收藏」分类，对应网页版 tQ：favorite_folder / video / music / compilation / playlet
enum DYCollectSub: String, CaseIterable, Identifiable {
    case folders, video, music, mix, series
    var id: String { rawValue }
    var title: String {
        switch self {
        case .folders: "我的收藏夹"
        case .video: "视频"
        case .music: "音乐"
        case .mix: "合集"
        case .series: "短剧"
        }
    }
}

enum DYListKind: String, CaseIterable, Identifiable {
    // 「私密作品」单独一栏
    case post, secret, like, collect, history, later
    var id: String { rawValue }
    /// 网页版「批量管理」在作品 / 私密作品 / 喜欢 / 收藏
    var supportsBatch: Bool { self == .post || self == .secret || self == .like || self == .collect }
    /// 作品类（可见范围 / 删除）
    var isWorks: Bool { self == .post || self == .secret }
    var title: String {
        switch self {
        case .post: "作品"
        case .secret: "私密作品"
        case .like: "喜欢"
        case .collect: "收藏"
        case .history: "历史"
        case .later: "稍后再看"
        }
    }
}

private struct DYListPage: Decodable { let status: Int; let items: [DYAweme]; let cursor: String; let hasMore: Bool; let code: Int?; let msg: String? }
private struct DYDanmakuPage: Decodable { let status: Int; let items: [DYDanmaku] }

private struct DYReplyPage: Decodable { let status: Int; let items: [DYComment]; let cursor: Int; let hasMore: Bool; let msg: String? }
/// 一次性结束标记（firstWithin 用：结果和超时谁先到算谁）
@MainActor final class DYOnceFlag { var done = false; init() {} }

private struct DYPublishResp: Decodable { let status: Int; let code: Int?; let msg: String?; let comment: DYComment?; let danmakuID: String?; let diagnostic: String?; var verify: String? = nil }
private struct DYUserResp: Decodable { let status: Int; let user: DYUser?; let msg: String?; var code: Int? = nil }
private struct DYSugResp: Decodable { let status: Int; let items: [DYSug] }

// MARK: - 接口

extension DouyinBridge {
    /// 列表通用：喜欢 / 收藏 / 历史 / 稍后再看 / 关注 / 搜索，统一回 (items, cursor, hasMore)
    private func list(_ js: String, _ args: [String: Any]) async throws -> (items: [DYAweme], cursor: String, hasMore: Bool) {
        let d: Data
        if js == Self.searchJS {
            let key = "video|\(args["kw"] ?? "")|\(args["cursor"] ?? "")"
            d = try await DYSearchGate.fetch(key: key) { [self] in try await self.call(js, args: args) }
        } else {
            d = try await call(js, args: args)
        }
        let p = try JSONDecoder().decode(DYListPage.self, from: d)
        if p.code == 8 || p.code == 2483 || (p.msg ?? "").contains("未登录") || (p.msg ?? "").contains("请先登录") {
            throw DYError.bad(js == Self.searchJS ? DYSearchGate.loginRequiredMessage : "抖音未登录：请在「我的」中登录后重试")
        }
        if js == Self.searchJS, p.status < 0 {
            throw DYError.bad(p.status == -2 || p.status == -3 ? "搜索请求超时，请稍后重试" : "搜索连接失败，请稍后重试")
        }
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        if js == Self.searchJS, let m = p.msg, m.hasPrefix("DIAG ") { DYLiveModel.log("DDSEARCH tab=video empty \(m)") }
        if js == Self.searchJS, let code = p.code, code != 0 {
            let message = p.msg.flatMap { $0.isEmpty ? nil : $0 } ?? "搜索暂不可用（\(code)）"
            throw DYError.bad(message)
        }
        return (p.items, p.cursor, p.hasMore)
    }

    func selfSecUid() async throws -> String {
        if let s = selfSecCache { return s }
        let u = try await selfProfile()
        selfSecCache = u.secUid
        return u.secUid
    }

    func selfProfile() async throws -> DYUser {
        let d = try await call(Self.selfJS, args: [:])
        let r = try JSONDecoder().decode(DYUserResp.self, from: d)
        if let u = r.user, !u.secUid.isEmpty { return u }
        // 只有抖音明确回了「未登录」才说未登录：以前超时 / 断网 / 403 / 风控空包也报「抖音未登录」
        // 「我的」据此自动弹登录页、评论恢复页判成登录作废——隔天冷启动网络一慢，用户就以为每天都被退出了
        if r.status < 0 { throw DYError.bad("读取账号资料超时或网络不通，请稍后重试") }
        guard r.status == 200 else { throw DYError.blocked("HTTP \(r.status)") }
        // 真未登录时抖音回 status_code 8 /「用户未登录」；既没错误码也没提示 = 被拦 / 空包，不是未登录
        if let m = r.msg, !m.isEmpty { throw DYError.bad(m) }
        if r.code == 8 { throw DYError.bad("抖音未登录") }
        throw DYError.blocked(r.code.map { "资料接口 code=\($0)" } ?? "资料接口返回为空")
    }

    func userProfile(_ sec: String) async throws -> DYUser {
        let d = try await call(Self.otherJS, args: ["sec": sec])
        let r = try JSONDecoder().decode(DYUserResp.self, from: d)
        guard let u = r.user else { throw DYError.bad(r.msg ?? "读取作者信息失败") }
        return u
    }

    func myList(_ kind: DYListKind, cursor: String) async throws -> (items: [DYAweme], cursor: String, hasMore: Bool) {
        switch kind {
        case .post:
            let sec = try await selfSecUid()
            // 私密作品在接口里被筛掉后，一页可能空了：接着往后拉（最多 5 页），免得列表以为到底了停在半路
            var cur = cursor
            for _ in 0..<5 {
                let r = try await list(Self.postJS, ["sec": sec, "cursor": cur])
                if !r.items.isEmpty || !r.hasMore || r.cursor == cur { return r }
                cur = r.cursor
            }
            return try await list(Self.postJS, ["sec": sec, "cursor": cur])
        case .secret:
            _ = try await selfSecUid()   // 没登录先报未登录
            return try await list(Self.privateJS, ["cursor": cursor])
        case .like:
            let sec = try await selfSecUid()
            return try await list(Self.likeJS, ["sec": sec, "cursor": cursor])
        case .collect: return try await list(Self.collectJS, ["cursor": cursor])
        case .history: return try await list(Self.historyJS, ["cursor": cursor])
        case .later: return try await list(Self.laterJS, ["cursor": cursor])
        }
    }

    func followFeed(cursor: String) async throws -> (items: [DYAweme], cursor: String, hasMore: Bool) {
        // 未登录时抖音的关注流接口不报错，会塞推荐内容（游客兜底）。
        // 只查本地 cookie 的 sessionid：以前先打一次 selfProfile，关注页首屏白等 0.3~1 秒。
        if cursor == "0" {
            let logged = await DYLoginState.hasSession()
            if !logged { throw DYError.bad("抖音未登录：请在「我的」中登录后重试") }
        }
        let r = try await list(Self.followJS, ["cursor": cursor])
        #if DEBUG
        if cursor == "0" {
            let me = try? await selfProfile()
            let who = me.map { "\($0.name)(关注\($0.following)/粉丝\($0.followers))" } ?? "未登录"
            let names = r.items.prefix(6).map { "\($0.author.name)[f\($0.author.follow ?? -1)]" }.joined(separator: " | ")
            DYLiveModel.log("DDFOLLOW me=\(who) n=\(r.items.count) more=\(r.hasMore) cur=\(r.cursor) first=\(names)")
        }
        #endif
        return r
    }

    /// 评论表情列表（抖音官方表情包，214 个；displayName 形如 [微笑]，发送时就发这个文本）
    func emojiList() async -> [DYEmoji] {
        guard let d = try? await call(Self.emojiJS, args: [:], attempts: 2),
              let r = try? JSONDecoder().decode(DYEmojiResp.self, from: d) else { return [] }
        let items = r.items.filter { !$0.displayName.isEmpty }
        #if DEBUG
        DYLiveModel.log("DDEMOJI status=\(r.status) n=\(items.count) hasUrl=\(items.filter { $0.url != nil }.count)")
        #endif
        return items
    }

    /// @ 面板的人：抖音评论 @ 的专用接口 familiar/atlist（返回「朋友」：互关/最近互动）
    func followingUsers(cursor: String = "0") async throws -> (items: [DYFriend], cursor: String, hasMore: Bool) {
        let d = try await call(Self.atListJS, args: ["cursor": cursor], attempts: 2)
        let p = try JSONDecoder().decode(DYFriendPage.self, from: d)
        // 发布包也记：换号后朋友头像排一直空，要看接口到底回了什么
        DYLiveModel.log("DDFOLLOWING status=\(p.status) n=\(p.items.count) more=\(p.hasMore)")
        if p.status != 200 { throw DYError.blocked("HTTP \(p.status)") }
        return (p.items, p.cursor, p.hasMore)
    }

    /// 视频分类搜索：在隐藏网页里跑（DYNativeJS.isPageOnly），按 cursor 翻页
    func search(_ kw: String, offset: String) async throws -> (items: [DYAweme], cursor: String, hasMore: Bool) {
        let r = try await list(Self.searchJS, ["kw": kw, "cursor": offset])
        DYLiveModel.log("DDSEARCH tab=video off=\(offset.split(separator: "|").first ?? "") sid=\(offset.contains("|") ? 1 : 0) n=\(r.items.count) more=\(r.hasMore)")
        return r
    }

    /// 抖音热搜
    func hotSearch() async -> [DYHot] {
        guard let d = try? await call(Self.hotJS, args: [:], attempts: 1) else { return [] }
        return (try? JSONDecoder().decode([DYHot].self, from: d)) ?? []
    }

    func suggest(_ kw: String) async -> [DYSug] {
        guard let d = try? await call(Self.sugJS, args: ["kw": kw], attempts: 1),
              let r = try? JSONDecoder().decode(DYSugResp.self, from: d) else { return [] }
        return r.items
    }

    func danmaku(_ id: String, durationMs: Int) async throws -> [DYDanmaku] {
        let d = try await call(Self.danmakuJS, args: ["id": id, "dur": String(max(durationMs, 15000))], attempts: 1)
        let r = try JSONDecoder().decode(DYDanmakuPage.self, from: d)
        return r.items.sorted { $0.offset < $1.offset }
    }

    /// 指定时间窗拉弹幕（毫秒）。
    func danmakuWindow(_ id: String, startMs: Int, endMs: Int, durationMs: Int) async throws -> [DYDanmaku] {
        let d = try await call(Self.danmakuWindowJS,
                               args: ["id": id, "from": String(startMs), "to": String(endMs), "dur": String(durationMs)],
                               attempts: 1)
        let r = try JSONDecoder().decode(DYDanmakuPage.self, from: d)
        return r.items.sorted { $0.offset < $1.offset }
    }

    /// 弹幕分窗拉取：接口单次请求只返回约 30 秒（实测传更长会被截断）。
    /// 所以按 30 秒一窗、并根据「上一次实际返回的最后一条时间」继续，保证时间轴连续覆盖，
    /// 不会出现「每 60 秒只补前 30 秒」那种一段一段的空档。
    func danmakuStream(_ id: String, durationMs: Int) -> AsyncStream<[DYDanmaku]> {
        AsyncStream { continuation in
            let task = Task {
                let total = max(durationMs, 15_000)
                let windowMs = 30_000
                var seen = Set<String>()
                var startMs = 0
                var rounds = 0
                while startMs < total, rounds < 40 {
                    if Task.isCancelled { break }
                    let endMs = min(startMs + windowMs, total)
                    do {
                        let chunk = try await self.danmakuWindow(id, startMs: startMs, endMs: endMs, durationMs: total)
                        let fresh = chunk.filter { seen.insert($0.id).inserted }
                        if !fresh.isEmpty { continuation.yield(fresh) }
                        if chunk.isEmpty {
                            startMs = endMs                                  // 整段没弹幕，直接跳到下一段
                        } else {
                            let maxMs = Int((chunk.map(\.offset).max() ?? 0) * 1000)
                            // 从实际覆盖到的地方继续；至少前进 5 秒，避免原地打转
                            startMs = max(startMs + 5_000, min(endMs, maxMs + 500))
                        }
                    } catch {
                        break
                    }
                    rounds += 1
                    // 控制请求节奏：既不给服务端压力，也让后面的段落在观看过程中陆续补齐
                    try? await Task.sleep(nanoseconds: 600_000_000)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func fetchReplies(_ id: String, commentID: String, cursor: Int) async throws -> (items: [DYComment], cursor: Int, hasMore: Bool) {
        if DYNative.enabled, let p = await DYNative.replies(id, commentID: commentID, cursor: cursor) { return p }
        if DYNative.nativeOnly { throw DYError.bad("原生接口失败：回复") }
        let d = try await call(Self.replyJS, args: ["id": id, "cid": commentID, "cursor": String(cursor)], attempts: 1)
        let p = try JSONDecoder().decode(DYReplyPage.self, from: d)
        guard p.status == 200 else { throw DYError.blocked(p.msg ?? "HTTP \(p.status)") }
        return (p.items, p.cursor, p.hasMore)
    }

    /// 发评论 / 回复评论（replyID 非空 = 回复那条）
    /// 回复楼中楼：replyID = 一级评论 cid，replyToReplyID = 被回复的那条楼中楼 cid（网页 publishCommentItem 同款）
    /// image：已经传到 ImageX 的评论图片（`uploadCommentImage` 的结果）。带图时正文可以为空；一次一张（网页同款）
    func publishComment(_ awemeID: String, text: String, replyID: String? = nil, replyToReplyID: String? = nil,
                        image: DYImageXUploadResult? = nil, meta: DYCommentMeta? = nil) async throws -> DYComment {
        // enterFrom 留空 = 网页路径按签名页当前地址自己判断；原生路径 referer 是视频页，固定 video_detail
        let meta = meta ?? DYCommentTiming.meta(awemeID, enterFrom: "")
        let args: [String: Any] = ["id": awemeID, "text": text, "reply": replyID ?? "0", "replyTo": replyToReplyID ?? "0",
                                   "imgUri": image?.uri ?? "", "imgW": String(image?.width ?? 0),
                                   "imgH": String(image?.height ?? 0), "imgFmt": image?.format ?? "",
                                   "sendCell": String(meta.sendCellMS), "videoCell": String(meta.videoCellMS),
                                   "enterFrom": meta.enterFrom]
        DYLiveModel.log("DDSEND comment meta send=\(meta.sendCellMS) video=\(meta.videoCellMS) from=\(meta.enterFrom)")
        let operationID = UUID().uuidString
        DYSessionWatch.shared.noteWrite("comment")
        DYLiveModel.log("DDSEND comment op=\(operationID) phase=prepare")
        // 原生直发（纯文字/回复）：自己签 a_bogus + 登录票据，不等签名页 SDK。
        // 只有「确定没发出去」才回落网页；明确拒绝、结果不明都不再发第二次。
        // 网页登录的会话不直发：App 自签直发评论连续第 4 条必被 403 并作废登录，评论只走签名页
        if image == nil, DYNative.enabled, DYNative.writeEnabled {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=native-start session=\(DYNativeTicket.hasTicket ? "native-login" : "web-login")")
            let identity = try? await selfProfile()
            let t0 = Date().timeIntervalSince1970
            switch await DYNative.publishComment(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                                 meta: meta, ticketWeb: web, op: operationID) {
            case .sent(let c):
                DYLiveModel.log("DDSEND comment op=\(operationID) phase=acknowledged via=native")
                return c
            case .rejected(let code, let msg):
                DYLiveModel.log("DDSEND comment op=\(operationID) phase=rejected via=native code=\(code)")
                if code == 8 { throw DYLoginExpired() }
                throw DYError.bad(msg?.isEmpty == false ? msg! : "评论被拒绝（\(code)），草稿已保留")
            case .unknown:
                DYLiveModel.log("DDSEND comment op=\(operationID) phase=reconcile via=native")
                if let mine = await Self.firstWithin(Self.reconcileTimeout, { [weak self] in
                    await self?.findMySentComment(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                                  imageSentAt: t0, identity: identity, hasImage: false)
                }) {
                    DYLiveModel.log("DDSEND comment op=\(operationID) phase=verified via=native")
                    return mine
                }
                throw DYCommentUnconfirmed(message: "结果未确认，可能已发出；先刷新评论区核对")
            case .needsVerify(let decision):
                // 抖音风控要求身份验证（短时间评论多了常见）。先回查确认确实没收下，再弹官方验证，通过后原生再发一次
                DYLiveModel.log("DDSEND comment op=\(operationID) phase=verify-required via=native")
                if let mine = await Self.firstWithin(Self.reconcileTimeout, { [weak self] in
                    await self?.findMySentComment(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                                  imageSentAt: t0, identity: identity, hasImage: false)
                }) {
                    DYLiveModel.log("DDSEND comment op=\(operationID) phase=verified via=native")
                    return mine
                }
                switch await DYPassportVerify.run(decision: decision) {
                case .passed:
                    if DYNativeTicket.hasTicket { await DYCookieJar.shared.pullFromWebKit(tag: "comment") }
                    switch await DYNative.publishComment(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                                         meta: meta, ticketWeb: web, op: operationID) {
                    case .sent(let c):
                        DYLiveModel.log("DDSEND comment op=\(operationID) phase=acknowledged via=native-after-verify")
                        return c
                    case .rejected(let code, let msg):
                        if code == 8 { throw DYLoginExpired() }
                        throw DYError.bad(msg?.isEmpty == false ? msg! : "评论被拒绝（\(code)），草稿已保留")
                    case .needsVerify:
                        DYLiveModel.log("DDSEND comment op=\(operationID) phase=verify-again via=native")
                        throw DYError.bad("验证通过了，但抖音仍要求验证，这条没发出去；草稿已保留，稍后再试")
                    case .unknown, .notSent:
                        throw DYCommentUnconfirmed(message: "结果未确认，可能已发出；先刷新评论区核对")
                    }
                case .cancelled:
                    throw DYError.bad("已取消身份验证，这条没发出去；草稿已保留")
                case .failed(let why):
                    throw DYError.bad("身份验证没完成（\(why)），这条没发出去；草稿已保留")
                }
            case .notSent(let why):
                if DYNative.nativeOnly {
                    DYLiveModel.log("DDSEND comment op=\(operationID) phase=native-not-sent native-only")
                    throw DYError.bad("原生发评论没发出（\(why)），草稿已保留")
                }
                DYLiveModel.log("DDSEND comment op=\(operationID) phase=native-fallback-web")
            }
        }
        guard await ensureWriteReady() else {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=not-ready")
            throw DYError.bad("评论签名页尚未就绪，未发送；草稿已保留")
        }
        // 在写入前获取本次身份；无法获取时可发一次，但不能把列表里的其他评论当作确认。
        let identity = try? await selfProfile()
        do {
            return try await publishViaAPI(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                           image: image, args: args, identity: identity, operationID: operationID, phase: "submit")
        } catch let v as DYCommentNeedsVerify {
            // 官方网页版同款：抖音要求身份验证 → 弹官方验证 → 通过后把同一条再发一次（只一次，不循环）
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=verify-required")
            switch await DYPassportVerify.run(decision: v.decision) {
            case .passed:
                do {
                    return try await publishViaAPI(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                                   image: image, args: args, identity: identity, operationID: operationID, phase: "resubmit")
                } catch is DYCommentNeedsVerify {
                    DYLiveModel.log("DDSEND comment op=\(operationID) phase=verify-again")
                    throw DYError.bad("验证通过了，但抖音仍要求验证，这条没发出去；草稿已保留，稍后再试")
                }
            case .cancelled:
                throw DYError.bad("已取消身份验证，这条没发出去；草稿已保留")
            case .failed(let why):
                throw DYError.bad("身份验证没完成（\(why)），这条没发出去；草稿已保留")
            }
        }
    }

    /// 接口方式发一次。抖音要求身份验证且确认没收下时抛 DYCommentNeedsVerify（由上层弹验证后重发一次）。
    private func publishViaAPI(_ awemeID: String, text: String, replyID: String?, replyToReplyID: String?, image: DYImageXUploadResult?,
                               args: [String: Any], identity: DYUser?, operationID: String, phase: String) async throws -> DYComment {
        let sentAt = Date().timeIntervalSince1970
        DYLiveModel.log("DDSEND comment op=\(operationID) phase=\(phase)")
        let d: Data
        do { d = try await call(Self.publishJS, args: args, attempts: 1) }
        catch {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=transport-unknown")
            throw DYCommentUnconfirmed(message: "结果未确认，可能已发出；先刷新评论区核对")
        }
        guard let r = try? JSONDecoder().decode(DYPublishResp.self, from: d) else {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=decode-unknown")
            throw DYCommentUnconfirmed(message: "回执无法识别，可能已发出；先刷新评论区核对")
        }
        // 服务端文案、正文、账号标识与响应全文不入日志。
        DYLiveModel.log("DDSEND comment op=\(operationID) phase=response status=\(r.status) code=\(r.code.map(String.init) ?? "nil") diag=\(r.diagnostic ?? "-")")
        if r.status == -4 {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=not-ready-js")
            throw DYError.bad("评论签名页尚未就绪，未发送；草稿已保留")
        }
        if r.code == 8 {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=verification-required")
            throw DYLoginExpired()
        }
        if r.status == 200, r.code == 0, let c = r.comment, Self.isServerCommentID(c.id) {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=acknowledged")
            return c
        }
        // 明确业务拒绝不回查为成功，也不重试写请求。
        if let code = r.code, code != 0 {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=rejected")
            throw DYError.bad(r.msg?.isEmpty == false ? r.msg! : "评论被拒绝（\(code)），草稿已保留")
        }
        // 回查有总时限：读接口在风控期间可能被安全 SDK 压住十几秒，界面不能一直转圈。
        DYLiveModel.log("DDSEND comment op=\(operationID) phase=reconcile")
        let started = Date()
        let mine = await Self.firstWithin(Self.reconcileTimeout) { [weak self] in
            await self?.findMySentComment(awemeID, text: text, replyID: replyID,
                                          replyToReplyID: replyToReplyID, imageSentAt: sentAt,
                                          identity: identity, hasImage: image != nil)
        }
        if let mine {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=verified")
            return mine
        }
        let waited = Int(Date().timeIntervalSince(started) * 1000)
        // 空回执 + 要求身份验证，且回查确认评论区里没有这条：确定没收下，交给上层弹验证
        if let decision = r.verify, !decision.isEmpty, r.comment == nil {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=needs-verify waitedMs=\(waited)")
            throw DYCommentNeedsVerify(decision: decision)
        }
        // 403 空响应：签名完整仍被拒，属于抖音对这次写入的拦截（常伴随验证要求），引导去网页版处理，不自动重发
        if r.status == 403 {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=blocked-403 waitedMs=\(waited)")
            throw DYLoginExpired()
        }
        DYLiveModel.log("DDSEND comment op=\(operationID) phase=unknown waitedMs=\(waited)")
        throw DYCommentUnconfirmed(message: "结果未确认，可能已发出；先刷新评论区核对")
    }

    /// 发送后回查的总时限（秒）。超时按「结果未知」处理，不当成功、不重发。
    static var reconcileTimeout: Double = 8

    /// 在时限内取结果：到点直接返回 nil，后台那次读取自己跑完即丢弃（WebView 里的 JS 调用无法取消）。
    static func firstWithin<T>(_ seconds: Double, _ work: @escaping @MainActor () async -> T?) async -> T? {
        let once = DYOnceFlag()
        return await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            Task { @MainActor in
                let v = await work()
                if !once.done { once.done = true; cont.resume(returning: v) }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                if !once.done { once.done = true; cont.resume(returning: nil) }
            }
        }
    }

    private static func isServerCommentID(_ id: String) -> Bool {
        !id.isEmpty && id != "0" && id.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    /// 仅核对本次身份、本次发送时间、精确正文和目标楼层；证据不足就是未知。
    /// 图片本身无法精确比对，纯图不作列表确认。最多只读本次目标楼层，不跨楼搜索。
    private func findMySentComment(_ awemeID: String, text: String, replyID: String?, replyToReplyID: String?,
                                   imageSentAt sentAt: Double, identity: DYUser?, hasImage: Bool) async -> DYComment? {
        guard !text.isEmpty, let me = identity, !me.secUid.isEmpty || !me.uid.isEmpty else { return nil }
        let parent = replyID.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
        let target = replyToReplyID.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
        let items: [DYComment]
        if let parent {
            guard let page = try? await fetchReplies(awemeID, commentID: parent, cursor: 0) else { return nil }
            items = page.items
        } else {
            guard target == nil, let page = try? await fetchComments(awemeID, cursor: 0) else { return nil }
            items = page.items
        }
        let now = Date().timeIntervalSince1970
        let matches = items.filter { c in
            // 若双方都有同类 ID，任何冲突都拒绝；至少要有一组稳定 ID 相等。
            let secMatches = !me.secUid.isEmpty && c.sec?.isEmpty == false && c.sec == me.secUid
            let uidMatches = !me.uid.isEmpty && c.uid?.isEmpty == false && c.uid == me.uid
            if !me.secUid.isEmpty, let sec = c.sec, !sec.isEmpty, sec != me.secUid { return false }
            if !me.uid.isEmpty, let uid = c.uid, !uid.isEmpty, uid != me.uid { return false }
            // 不给时间向前容差；服务端只有秒级时间而无法排除发送前旧评论时，宁可保持未知。
            guard secMatches || uidMatches, Self.isServerCommentID(c.id), c.text == text,
                  c.time >= sentAt, c.time <= now,
                  !hasImage || !(c.images ?? []).isEmpty else { return false }
            let actualParent = c.parent.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
            let actualTarget = c.replyTo.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
            return actualParent == parent && actualTarget == target
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// 发完回复后核对：在那条一级评论的回复里翻前 3 页找这条 id。nil = 读不到，核对不了。
    func replyIsVisible(_ awemeID: String, thread: String, id: String) async -> Bool? {
        var cursor = 0
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)); cursor = 0 }
            for _ in 0..<3 {
                guard let page = try? await fetchReplies(awemeID, commentID: thread, cursor: cursor) else { return nil }
                if page.items.contains(where: { $0.id == id }) { return true }
                guard page.hasMore, !page.items.isEmpty else { break }
                cursor = page.cursor
            }
        }
        return false
    }

    /// 删除评论（自己发的，或自己作品下的）。只在用户确认之后调用，不重试。
    func deleteComment(_ cid: String) async throws -> DYActionResult {
        await ensureWriteReady()
        let d = try await call(Self.deleteCommentJS, args: ["cid": cid], attempts: 1)
        let r = try JSONDecoder().decode(DYPublishResp.self, from: d)
        DYLiveModel.log("DDSEND comment-delete status=\(r.status) code=\(r.code.map(String.init) ?? "nil") msg=\(r.msg ?? "-")")
        return Self.manageResult(DYManageResp(status: r.status, statusCode: r.code, msg: r.msg))
    }

    /// 发视频弹幕（offset 秒 = 出现在视频的哪个时间点）
    func postDanmaku(_ awemeID: String, text: String, offset: Double) async throws -> String {
        let d = try await call(Self.danmakuPostJS, args: ["id": awemeID, "text": text, "offset": String(Int(max(0, offset) * 1000))], attempts: 1)
        let r = try JSONDecoder().decode(DYPublishResp.self, from: d)
        DYLiveModel.log("DDSEND danmaku status=\(r.status) code=\(r.code ?? -1) msg=\(r.msg ?? "-") id=\(r.danmakuID ?? "-")")
        if r.code == 8 { throw DYError.bad("抖音未登录") }
        guard r.status == 200, (r.code ?? 0) == 0 else {
            throw DYError.bad(r.msg?.isEmpty == false ? r.msg! : "发送失败（HTTP \(r.status) / \(r.code ?? -1)）")
        }
        return r.danmakuID ?? UUID().uuidString
    }

    private static let cmap = #"""
    const cmapImg = o => { const u = o && o.url_list && o.url_list[0]; return u ? { u, w: o.width || 0, h: o.height || 0 } : null; };
    const cmapImages = c => (c.image_list || []).map(x => {
      const m = cmapImg(x.medium_url) || cmapImg(x.thumb_url) || cmapImg(x.crop_url) || cmapImg(x.origin_url);
      const o = cmapImg(x.origin_url) || m;
      return m ? { thumb: m.u, full: o.u, w: o.w || m.w, h: o.h || m.h } : null;
    }).filter(Boolean);
    const cmap = c => c ? ({ id: typeof c.cid === 'string' ? c.cid : Number.isSafeInteger(c.cid) ? String(c.cid) : '', text: c.text || '', name: (c.user && c.user.nickname) || '', sec: (c.user && c.user.sec_uid) || null, avatar: c.user && first(c.user.avatar_thumb),
      digg: c.digg_count || 0, time: c.create_time || Math.floor(Date.now() / 1000), replies: 0, ip: c.ip_label || null,
      images: cmapImages(c) }) : null;
    """#

    // 网页版同款：params 放 app_name/enter_from，body 放 aweme_id/text（安全 SDK 会自动补签名头）
    #if DEBUG
    static var capturePublishJS: String { publishJS }
    #endif
    static let publishJS = cmap + #"""
    // 网页版写接口带这几个身份参数（只在 cookie 里）：msToken / webid / verifyFp(=fp=s_v_web_id)
    const ck = n => { const c = (typeof document !== 'undefined' && document.cookie) || ''; const m = c.match(new RegExp('(?:^|;\\s*)' + n + '=([^;]*)')); return m ? decodeURIComponent(m[1]) : ''; };
    const fp = ck('s_v_web_id') || ck('verifyFp');
    const ident = { msToken: ck('msToken'), webid: ck('webid'), verifyFp: fp, fp: fp };
    const haveIdent = Object.keys(ident).filter(k => ident[k]).join(',');
    // 来源页跟 referer 一致：推荐页 recommend，其余（视频页等）video_detail
    const loc = typeof location !== 'undefined' ? location : null;
    const autoFrom = (loc && loc.pathname === '/' && /recommend=1/.test(loc.search)) ? 'recommend' : 'video_detail';
    const from = (typeof enterFrom !== 'undefined' && typeof enterFrom === 'string' && enterFrom) ? enterFrom : autoFrom;
    const P = q(Object.assign({ app_name: 'aweme', enter_from: from, previous_page: from }, ident));
    // 字段与顺序照官方网页客户端：两个耗时报真实毫秒，粘贴标记与排序标记每条都带
    const body = new URLSearchParams({ aweme_id: id, comment_send_celltime: String((typeof sendCell !== 'undefined' && sendCell) || '0'),
                                       comment_video_celltime: String((typeof videoCell !== 'undefined' && videoCell) || '0'),
                                       one_level_comment_rank: '-1', paste_edit_method: 'non_paste', text: text, text_extra: '[]' });
    if (reply && reply !== '0') { body.set('reply_id', reply); body.set('reply_to_reply_id', (replyTo && replyTo !== '0') ? replyTo : '0'); }
    // 带图：网页评论框传完图后往 body 里多放这几个字段；不带图时请求形状不变
    const hasImage = typeof imgUri === 'string' && imgUri !== '';
    if (hasImage) {
      body.set('image_uri_list', imgUri); body.set('image_widths', imgW); body.set('image_heights', imgH); body.set('image_formats', imgFmt);
    }
    // 等安全 SDK 挂钩完成再发；x-secsdk-csrf-token: DOWNGRADE 是网页版写接口的 CSRF 降档标记
    const sdk = typeof sdkReady === 'function' ? await sdkReady(6000) : false;
    if (!sdk) return JSON.stringify({ status: -4, code: null, msg: '评论签名页尚未就绪，未发送；草稿已保留', comment: null, danmakuID: null, diagnostic: 'sdk=false phase=not-ready' });
    const r = await req('POST', '/aweme/v1/web/comment/publish?' + P, body.toString(), { 'x-secsdk-csrf-token': 'DOWNGRADE' });
    const raw = r.t || '', parsed = parse(raw), d = parsed || {};
    const kind = !raw.trim() ? 'empty' : parsed !== null ? 'json' : /^\s*</.test(raw) ? 'html' : 'other';
    // 只记录形状，不记录响应正文、评论内容、cookie 或 token；写操作不自动重试。
    const keys = Object.keys(d).filter(k => /^[a-zA-Z_]+$/.test(k)).slice(0, 12).join(',');
    const signed = /a_bogus=/.test(r.u || '');
    const hooked = (f) => { try { return !/native code/.test(f().toString()); } catch (e) { return 'na'; } };
    const diagnostic = 'kind=' + kind + ' chars=' + raw.length + ' keys=' + keys + ' ident=' + (haveIdent || 'none')
      + ' sdk=' + sdk + ' signed=' + signed + ' img=' + hasImage + ' imgBack=' + ((d.comment && d.comment.image_list) || []).length
      // 只记 id：请求挂在哪条下面、抖音实际挂到哪条下面、评论状态（判断「发出了却看不到」）
      + ' req=' + (typeof reply === 'string' && reply ? reply : '0') + '/' + (typeof replyTo === 'string' && replyTo ? replyTo : '0')
      + ' got=' + (d.comment ? String(d.comment.reply_id ?? '-') + '/' + String(d.comment.reply_to_reply_id ?? '-') + ' st=' + String(d.comment.status ?? '-') : '-')
      // 只记验证相关响应头「有没有」，不记值（官方网页版靠它们弹滑块/短信验证后重发）
      + (() => { const h = String(r.h || '').toLowerCase(); const f = n => h.includes('\n' + n + ':') ? 1 : 0;
          return ' vp=' + f('x-tt-verify-passport-decision') + ' bt=' + f('bdturing-verify') + ' vc=' + f('x-vc-bdturing-parameters')
            + ' tg=' + f('bd-ticket-guard-result') + ' shark=' + ((d.data && d.data.shark_decision_conf) ? 1 : 0)
            + ' tgr=' + (() => { const m = h.match(/\nbd-ticket-guard-result:\s*([^\r\n]*)/); if (!m) return '-'; const v = m[1].trim(); return /^-?\d{1,6}$/.test(v) ? v : 'x'; })(); })()
      + ' xhrHooked=' + hooked(() => XMLHttpRequest.prototype.send)
      + ' fetchHooked=' + hooked(() => window.fetch);
    const fallback = kind === 'empty' ? '抖音返回空响应，未能确认评论是否发送，请勿连续重发'
      : kind === 'html' ? '抖音返回了网页而非评论结果，请在网页版查看是否有验证提示'
      : '未收到有效的评论确认结果，请勿连续重发';
    const msg = d.status_msg || ((!d.comment || d.status_code !== 0 || r.s !== 200) ? fallback : null);
    // 抖音要求身份验证时把头的原值交回 App（只在内存里转给官方验证组件，不进日志）
    const vm = String(r.h || '').match(/\nx-tt-verify-passport-decision:\s*([^\r\n]*)/i);
    const verify = !d.comment && vm && vm[1].trim() ? vm[1].trim() : null;
    return JSON.stringify({ status: r.s, code: d.status_code ?? null, msg, comment: cmap(d.comment), danmakuID: null, diagnostic, verify });
    """#

    static let deleteCommentJS = #"""
    if (typeof sdkReady === 'function') await sdkReady(6000);
    const r = await req('POST', '/aweme/v1/web/comment/delete?' + q({ cid: cid, channel_id: '0', app_name: 'aweme' }), '');
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, code: d.status_code ?? null, msg: d.status_msg || null, comment: null, danmakuID: null });
    """#

    static let danmakuPostJS = #"""
    if (typeof sdkReady === 'function') await sdkReady(6000);
    const r = await req('POST', '/aweme/v1/web/danmaku/post_v2/?' + q({ item_id: id, offset_time: offset, text: text, user_id: '', enter_from: 'video_detail', previous_page: 'video_detail' }), '');
    const d = parse(r.t) || {};
    const dm = d.danmaku || d.data || {};
    return JSON.stringify({ status: r.s, code: d.status_code ?? null, msg: d.status_msg || (r.s === 200 ? null : (r.t || '').slice(0, 80)), comment: null,
      danmakuID: dm.danmaku_id ? String(dm.danmaku_id) : (d.danmaku_id ? String(d.danmaku_id) : null) });
    """#

    static let danmakuDeleteJS = #"""
    const r = await req('POST', '/aweme/v1/web/danmaku/delete_v2/?' + q({ app_name: 'aweme', format: 'json', user_type: '1', danmaku_id: did }), '');
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, code: d.status_code ?? null, msg: d.status_msg || null, comment: null, danmakuID: null });
    """#

    // MARK: JS（requestJS 里有 req / base / parse / first / q / mapA）

    private static let listTail = #"""
    const pack = (r, d, arr, cur, more) => JSON.stringify({ status: r.s, code: d.status_code ?? null, msg: d.status_msg || (r.s === 200 ? null : (r.t || '').slice(0, 80)),
      items: (arr || []).filter(a => a && (a.video || a.images) && !a.is_ads).map(mapA), cursor: String(cur ?? 0), hasMore: !!more });
    """#

    private static let userMap = #"""
    const coverOf = raw => {
      if (!raw) return null;
      const item = Array.isArray(raw) ? raw[0] : raw;
      return first(item);
    };
    const umap = u => u ? ({ name: u.nickname || '', avatar: first(u.avatar_larger) || first(u.avatar_thumb), signature: u.signature || '',
      secUid: u.sec_uid || '', uid: u.uid ? String(u.uid) : '', followers: u.follower_count || u.mplatform_followers_count || 0, following: u.following_count || 0,
      likes: u.total_favorited || 0, works: u.aweme_count || 0, ip: u.ip_location || null,
      cover: coverOf(u.cover_url) || coverOf(u.white_cover_url) }) : null;
    """#

    static let selfJS = userMap + #"""
    const r = await req('GET', '/aweme/v1/web/user/profile/self/?' + q({ publish_video_strategy_type: '2', source: 'channel_pc_web', personal_center_strategy: '1' }));
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, user: umap(d.user), msg: d.status_msg || null, code: typeof d.status_code === 'number' ? d.status_code : null });
    """#

    static let otherJS = userMap + #"""
    const r = await req('GET', '/aweme/v1/web/user/profile/other/?' + q({ sec_user_id: sec, publish_video_strategy_type: '2', personal_center_strategy: '1' }));
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, user: umap(d.user), msg: d.status_msg || null });
    """#

    static let postJS = listTail + #"""
    const r = await req('GET', '/aweme/v1/web/aweme/post/?' + qPost({ sec_user_id: sec, max_cursor: cursor, locate_query: 'false', show_live_replay_strategy: '1', need_time_list: '1', time_list_query: '0', whale_cut_token: '', cut_version: '1', count: '18' }));
    const d = parse(r.t) || {};
    // 自己的作品：origin_cover 是全黑占位图，改用 cover
    (d.aweme_list || []).forEach(a => { if (a) a.__ddSelfList = true; });
    // 私密作品单独在「私密作品」栏，这里不再混着显示。
    // status.private_status：0 公开 / 1 私密 / 2 好友可见（网页版枚举）；好友可见仍留在「作品」
    const list = (d.aweme_list || []).filter(a => !(a && a.status && Number(a.status.private_status) === 1));
    return pack(r, d, list, d.max_cursor, d.has_more);
    """#

    /// 私密作品（网页版「私密作品」栏同一接口；只有自己能看）
    static let privateJS = listTail + #"""
    const r = await req('GET', '/aweme/v1/web/private/aweme/?' + qPost({ max_cursor: cursor, min_cursor: '0', count: '18' }));
    const d = parse(r.t) || {};
    (d.aweme_list || []).forEach(a => { if (a) a.__ddSelfList = true; });
    return pack(r, d, d.aweme_list, d.max_cursor, d.has_more);
    """#

    static let likeJS = listTail + #"""
    const r = await req('GET', '/aweme/v1/web/aweme/favorite/?' + q({ sec_user_id: sec, max_cursor: cursor, min_cursor: '0', count: '18', cut_version: '1' }));
    const d = parse(r.t) || {};
    return pack(r, d, d.aweme_list, d.max_cursor, d.has_more);
    """#

    static let collectJS = listTail + #"""
    const r = await req('POST', '/aweme/v1/web/aweme/listcollection/?' + q({ cursor: cursor, count: '18' }), 'count=18&cursor=' + cursor);
    const d = parse(r.t) || {};
    return pack(r, d, d.aweme_list, d.cursor, d.has_more);
    """#

    static let historyJS = listTail + #"""
    const r = await req('GET', '/aweme/v1/web/history/read/?' + q({ max_cursor: cursor, count: '20' }));
    const d = parse(r.t) || {};
    return pack(r, d, d.aweme_list, d.max_cursor, d.has_more);
    """#

    static let laterJS = listTail + #"""
    const r = await req('GET', '/aweme/v1/web/watchlater/list/?' + q({ cursor: cursor, count: '20', offset: cursor }));
    const d = parse(r.t) || {};
    const arr = (d.items || []).map(x => x && (x.aweme || x.aweme_info || x)).filter(Boolean);
    return pack(r, d, arr, (d.offset ?? 0), d.has_more);
    """#

    static let followJS = listTail + #"""
    if (typeof sdkReady === 'function') await sdkReady(6000);
    const r = await req('GET', '/aweme/v1/web/follow/feed/?' + q({ cursor: cursor, level: '1', count: '20', pull_type: cursor === '0' ? '0' : '2' }));
    const d = parse(r.t) || {};
    const arr = (d.data || []).map(x => x && (x.aweme || x.aweme_info)).filter(Boolean);
    return pack(r, d, arr, d.cursor, d.has_more);
    """#

    static let emojiJS = #"""
    const r = await req('GET', '/aweme/v1/web/emoji/list/?' + q({}));
    const d = parse(r.t) || {};
    const arr = (d.emoji_list || []).filter(e => e && e.display_name && !e.hide)
      .map(e => ({ displayName: e.display_name, url: ((e.emoji_url || {}).url_list || [])[0] || null }));
    return JSON.stringify({ status: r.s, items: arr });
    """#

    static let atListJS = #"""
    const r = await req('GET', '/aweme/v1/web/familiar/atlist/?' + q({ count: '20', cursor: cursor, scene: 'comment' }));
    const d = parse(r.t) || {};
    const arr = (d.user_list || []).filter(u => u).map(u => ({
      name: u.nickname || '',
      avatar: first(u.avatar_thumb) || first(u.avatar_168x168) || first(u.avatar_300x300),
      secUid: u.sec_uid || ''
    }));
    return JSON.stringify({ status: r.s, items: arr, cursor: String(d.cursor || 0), hasMore: !!d.has_more });
    """#

    static let searchJS = listTail + #"""
    // 游标「offset|search_id」：第二页起带第一页的 search_id（同网页版翻页），否则抖音回 verify_check
    const [off, sid] = String(cursor || '0').split('|');
    const r = await req('GET', '/aweme/v1/web/search/item/?' + q(Object.assign({ search_channel: 'aweme_video_web', keyword: kw, search_source: 'normal_search',
      query_correct_type: '1', is_filter_search: '0', from_group_id: '', offset: off, count: off === '0' ? '20' : '10',
      need_filter_settings: off === '0' ? '1' : '0', list_type: 'single' }, sid ? { search_id: sid } : {})));
    const d = parse(r.t) || {};
    const arr = (d.data || []).map(x => x && (x.aweme_info || x.aweme)).filter(Boolean);
    const nilT = (d.search_nil_info && (d.search_nil_info.search_nil_type || d.search_nil_info.search_nil_item)) || '';
    if (!arr.length) return JSON.stringify({ status: r.s, code: d.status_code ?? null, msg: 'DIAG nil=' + (nilT || '-') + ' len=' + (r.t || '').length + ' keys=' + Object.keys(d).slice(0, 10).join('|'), items: [], cursor: String(cursor), hasMore: false });
    return pack(r, d, arr, String(d.cursor ?? 0) + '|' + (sid || (d.log_pb && d.log_pb.impr_id) || (d.extra && d.extra.logid) || ''), d.has_more);
    """#

    static let hotJS = #"""
    const r = await req('GET', '/aweme/v1/web/hot/search/list/?' + q({ detail_list: '1', source: '6', board_type: '0', board_sub_type: '' }));
    const d = parse(r.t) || {};
    const wl = ((d.data || {}).word_list) || [];
    return JSON.stringify(wl.filter(w => w && w.word).map(w => ({ word: w.word, hot: w.hot_value || 0, pos: w.position ?? null })));
    """#

    static let sugJS = #"""
    const r = await req('GET', '/aweme/v1/web/search/sug/?' + q({ keyword: kw, source: 'aweme_video_web', from_group_id: '' }));
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, items: (d.sug_list || []).map(s => ({ word: s.content || '' })).filter(s => s.word) });
    """#

    static let danmakuJS = #"""
    const r = await req('GET', '/aweme/v1/web/danmaku/get_v2/?' + q({ app_name: 'aweme', format: 'json', group_id: id, item_id: id, start_time: '0', end_time: dur, duration: dur }));
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, items: (d.danmaku_list || []).filter(x => x && x.text).map(x => ({ id: String(x.danmaku_id), text: x.text, offset: (x.offset_time || 0) / 1000 })) });
    """#

    /// 诊断用：同一接口，显式指定 start_time/end_time 窗口
    static let danmakuWindowJS = #"""
    const r = await req('GET', '/aweme/v1/web/danmaku/get_v2/?' + q({ app_name: 'aweme', format: 'json', group_id: id, item_id: id, start_time: from, end_time: to, duration: dur }));
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, items: (d.danmaku_list || []).filter(x => x && x.text).map(x => ({ id: String(x.danmaku_id), text: x.text, offset: (x.offset_time || 0) / 1000 })) });
    """#

    static let replyJS = #"""
    let r = await req('GET', '/aweme/v2/web/comment/list/reply/?' + q({ item_id: id, comment_id: cid, cut_version: '1', cursor: cursor, count: '10', item_type: '0' }));
    let d = parse(r.t);
    if (!d || !Array.isArray(d.comments)) {
      r = await req('GET', '/aweme/v1/web/comment/list/reply/?' + q({ item_id: id, comment_id: cid, cut_version: '1', cursor: cursor, count: '10', item_type: '0' }));
      d = parse(r.t);
    }
    if (!d) {
      r = await req('GET', '/aweme/v1/web/comment/list/reply/?' + q({ item_id: id, comment_id: cid, cursor: cursor, count: '10', item_type: '0', whale_cut_token: '', cut_version: '1', rcFT: '' }));
      d = parse(r.t);
    }
    if (!d) return JSON.stringify({ status: r.s === 200 ? 403 : r.s, items: [], cursor: 0, hasMore: false, msg: '抖音没返回回复（网页接口受限）' });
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
    const items = (d.comments || []).map(c => ({
      id: ddCommentID(c), text: c.text || '', name: (c.user && c.user.nickname) || '', sec: (c.user && c.user.sec_uid) || null, avatar: c.user && first(c.user.avatar_thumb),
      digg: c.digg_count || 0, time: c.create_time || 0, replies: 0, ip: c.ip_label || null,
      images: ddImages(c), sticker: ddSticker(c),
      uid: ddStableID(c.user && c.user.uid),
      parent: ddStableID(c.reply_id),
      replyTo: ddStableID(c.reply_to_reply_id),
      replyToName: c.reply_to_username || null }));
    return JSON.stringify({ status: r.s, items, cursor: d.cursor || 0, hasMore: !!d.has_more, msg: null });
    """#
}

/// 播放时保持屏幕常亮：短视频 / 直播正在出画时登记，暂停、切后台、离开页面时撤销。
/// 没有任何登记者（或 App 不在前台）就交还给系统自动锁定。
@MainActor enum DDScreenAwake {
    private static var holders: Set<UUID> = []
    private static var observing = false

    static func set(_ owner: UUID, awake: Bool) {
        install()
        if awake { holders.insert(owner) } else { holders.remove(owner) }
        apply()
    }

    private static func install() {
        guard !observing else { return }
        observing = true
        let nc = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification,
                     UIApplication.didEnterBackgroundNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { apply() }
            }
        }
    }

    private static func apply() {
        let want = !holders.isEmpty && UIApplication.shared.applicationState == .active
        if UIApplication.shared.isIdleTimerDisabled != want { UIApplication.shared.isIdleTimerDisabled = want }
    }
}

/// 当前在播视频的进度（PlayerPage 周期性写入；发弹幕时取）
@MainActor enum DDNowPlaying {
    static var id = ""
    static var time: Double = 0
    /// 正在写进度的播放器实例；滑走 / 页面消失时清空并记下时刻
    private static var owner: UUID?
    private static var releasedAt = Date.distantPast

    static func note(_ id: String, _ time: Double, owner: UUID) {
        self.id = id; self.time = time; self.owner = owner
    }

    /// whilePlaying = 当前页还在前台就被拆掉（视图重建）；滑走只清空，不算可接手
    static func release(_ owner: UUID, whilePlaying: Bool) {
        guard self.owner == owner else { return }
        self.owner = nil
        if whilePlaying { releasedAt = Date() }
    }

    /// 同一条视频的播放器被 SwiftUI 重建
    /// 新实例建好时外层的 resume 还是旧值（旧实例 onDisappear 才回写），直接接旧实例的实时进度，否则从头播。
    static func handoff(_ id: String, to instance: UUID) -> Double? {
        guard self.id == id, time.isFinite, time > 0 else { return nil }
        let liveElsewhere = owner != nil && owner != instance
        guard liveElsewhere || Date().timeIntervalSince(releasedAt) < 1.5 else { return nil }
        return time
    }
}

// MARK: - 弹幕调度策略

/// 仅影响视频滚动弹幕：上方三分之一、密度限流与短时间相同内容去重。
enum DYDanmakuPolicy {
    static let laneHeight: CGFloat = 28
    static let gap: CGFloat = 28
    static let densityKey = "douyin_video_danmaku_density_v1"
    /// 10 秒内重复弹幕去重：固定开
    static let deduplicate = true

    enum Density: Int, CaseIterable, Identifiable {
        case sparse = 0, standard = 1, dense = 2
        var id: Int { rawValue }
        var title: String {
            switch self { case .sparse: "稀疏"; case .standard: "标准"; case .dense: "密集" }
        }
        var maxLanes: Int {
            switch self { case .sparse: 2; case .standard: 4; case .dense: 6 }
        }
        var maxPerSecond: Int {
            switch self { case .sparse: 1; case .standard: 2; case .dense: 4 }
        }
    }
    struct Region { let top: CGFloat; let bottom: CGFloat; let lanes: Int }
    struct Placed { let d: DYDanmaku; let lane: Int; let width: CGFloat; let dur: Double; let start: Double }

    static func region(height: CGFloat, topInset: CGFloat, density: Density) -> Region {
        guard height.isFinite, height >= 0, topInset.isFinite else { return Region(top: 0, bottom: 0, lanes: 0) }
        let bottom = height / 3
        let top = max(0, topInset) + 100
        let available = max(0, ((bottom - top) / laneHeight).rounded(.down))
        return Region(top: top, bottom: bottom, lanes: Int(min(CGFloat(density.maxLanes), available)))
    }

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "zh_CN"))
            .split(whereSeparator: { $0.isWhitespace }).joined()
    }

    static func layout(_ items: [DYDanmaku], w: CGFloat, lanes: Int, speed: CGFloat,
                       density: Density, deduplicate: Bool) -> [Placed] {
        guard w.isFinite, w > 0, speed.isFinite, speed > 0, lanes > 0 else { return [] }
        let laneCount = min(lanes, density.maxLanes)
        var free = Array(repeating: -Double.infinity, count: laneCount)
        var out: [Placed] = []
        var seenIDs = Set<String>(), lastShown: [String: Double] = [:]
        // 源数据一扎堆就只放前几条、后面直接丢，视觉上会「一片一片」。
        // 改成：能放就放在原时刻；轨道都占着就顺延（最多 2.5 秒），把成团的弹幕摊成连续流。
        let maxDelay = 2.5
        let sorted = items.enumerated().filter { $0.element.offset.isFinite && $0.element.offset >= 0 }
            .sorted { $0.element.offset == $1.element.offset ? $0.offset < $1.offset : $0.element.offset < $1.element.offset }
        for entry in sorted {
            let d = entry.element
            let text = normalized(d.text)
            guard !d.id.isEmpty, !text.isEmpty, !seenIDs.contains(d.id) else { continue }
            if deduplicate, let last = lastShown[text], d.offset - last < 10 { continue }
            let width = d.text.unicodeScalars.reduce(CGFloat(6)) { $0 + ($1.value < 0x2E80 ? 9 : 16) }
            // 选最早空出来的轨道
            var lane = -1
            var start = Double.infinity
            for (i, f) in free.enumerated() {
                let candidate = max(d.offset, f)
                if candidate < start { start = candidate; lane = i }
            }
            guard lane >= 0, start - d.offset <= maxDelay else { continue }
            free[lane] = start + Double((width + gap) / speed)
            out.append(Placed(d: d, lane: lane, width: width, dur: Double((w + width) / speed), start: start))
            seenIDs.insert(d.id); lastShown[text] = d.offset
        }
        return out
    }
}

// MARK: - 弹幕层（视频）

/// 弹幕时钟：播放器每 0.25 秒报一次进度，弹幕按帧插值出「现在」的视频时间，否则位置一跳一跳。
/// 播放器报一次就校准一次（锚点 = 报的时间 + 报的时刻），中间按播放速率往前推。
struct DYDanmakuClock {
    var anchorTime: Double = 0
    var anchorDate = Date()
    var rate: Double = 1
    var playing = false
    /// 微调速率（±8%）：跟播放器对不上时不再把位置往回拽，而是让弹幕稍快/稍慢一点点追上。
    /// 原来每 0.25 秒把锚点拉回一次 → 弹幕每秒往回抖 4 下（实测平稳时偏差 20～90ms），看着不顺。
    var slew: Double = 0
    /// 快进/拖动后的「冷静期」：播放器在重建音频、缓冲，报上来的时间与暂停状态在抖，只做平滑追赶不硬跳
    var settleUntil = Date.distantPast
    /// 用户每跳转一次 +1：弹幕层看到变化就清屏、从新位置重新出（抖音同款）
    var epoch = 0

    func now(_ d: Date) -> Double {
        playing ? anchorTime + d.timeIntervalSince(anchorDate) * rate * (1 + slew) : anchorTime
    }

    /// 用户主动跳转（拖进度、快进/快退）：直接对齐到目标，并进入冷静期
    mutating func seek(_ t: Double, playing p: Bool, rate r: Double) {
        anchorTime = t; anchorDate = Date(); playing = p; rate = r; slew = 0
        settleUntil = Date().addingTimeInterval(2.5)
        epoch += 1
    }

    /// 用户点了暂停/播放：立刻生效
    mutating func userToggle(_ t: Double, playing p: Bool, rate r: Double) {
        settleUntil = .distantPast
        anchorTime = t; anchorDate = Date(); playing = p; rate = r; slew = 0
    }

    /// 诊断：每次校准时预测值与播放器报告值的偏差（秒）
    static var errSamples: [Double] = []

    mutating func sync(_ t: Double, playing p: Bool, rate r: Double) {
        let now = Date()
        let predicted = self.now(now)
        let err = t - predicted
        let settling = now < settleUntil
        if p, playing {
            Self.errSamples.append(err)
            if Self.errSamples.count >= 40 {
                let e = Self.errSamples
                let absMax = e.map { abs($0) }.max() ?? 0
                let mean = e.reduce(0, +) / Double(e.count)
                DYLiveModel.log("DDDMCLOCK n=\(e.count) mean=\(String(format: "%+.3f", mean))s maxAbs=\(String(format: "%.3f", absMax))s over50ms=\(e.filter { abs($0) > 0.05 }.count)")
                Self.errSamples.removeAll()
            }
        }
        // 冷静期里播放器短暂报「暂停」（缓冲）不跟着停；其余情况状态/倍速变了就硬对齐
        let pausedBlip = settling && !p && playing
        let stateChanged = !pausedBlip && (p != playing || r != rate)
        let hardLimit = settling ? 1.5 : 0.35
        if stateChanged || !playing || abs(err) > hardLimit {
            anchorTime = t; anchorDate = now; slew = 0
            if !pausedBlip { playing = p }
            rate = r
            return
        }
        // 连续：位置不跳，只在 1 秒内用 ±8% 的速率把偏差追平
        anchorTime = predicted; anchorDate = now
        slew = max(-0.08, min(0.08, err / max(rate, 0.25)))
        if settling, abs(err) < 0.1 { settleUntil = .distantPast }
        rate = r
    }
}

/// 抖音同款滚动弹幕：所有弹幕同一速度从右往左飘（同速 → 同一轨道里后面的永远追不上前面的）。
/// 轨道按「前一条尾巴已经完全进屏 + 间距」分配，整条视频一次排好（布局只在弹幕列表 / 屏幕宽变化时重算）；
/// 某个时刻所有轨道都满就丢掉这一条（抖音也是这样）。
/// 位置用 TimelineView(.animation) 逐帧算（跟屏幕刷新率走，ProMotion 上 120Hz），不靠 SwiftUI 补间动画。
struct DYDanmakuLayer: View {
    let items: [DYDanmaku]
    let clock: DYDanmakuClock
    let topInset: CGFloat
    @AppStorage(DYDanmakuPolicy.densityKey) private var densityRaw = DYDanmakuPolicy.Density.standard.rawValue
    @AppStorage(DYDanmakuStyle.fontSizeKey) private var fontSizeSetting = DYDanmakuStyle.defaultFontSize
    @AppStorage(DYDanmakuStyle.opacityKey) private var opacitySetting = DYDanmakuStyle.defaultOpacity
    private let deduplicate = DYDanmakuPolicy.deduplicate

    private var renderItems: [DYDanmaku] {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_DM_STRESS"] == "1" {
            return (0..<600).map { DYDanmaku(id: "stress-\($0)", text: "弹幕流畅度测试 \($0)", offset: Double($0) * 0.15) }
        }
        #endif
        return items
    }

    var body: some View {
        GeometryReader { g in
            let density = DYDanmakuPolicy.Density(rawValue: densityRaw) ?? .standard
            // 全出血容器可能报 0 安全区，弹幕会从标题栏里开始；取窗口安全区兜底，避开灵动岛和标题栏
            let region = DYDanmakuPolicy.region(height: g.size.height,
                                                topInset: max(topInset, DYDuoMetrics.windowSafeTop),
                                                density: density)
            // 字号变大后轨道变高：按新行高重算这块区域能放几条轨道
            let lanes = min(density.maxLanes, Int(max(0, (region.bottom - region.top) / DYDanmakuStyle.laneHeight)))
            DYDanmakuLiveSurface(items: renderItems, clock: clock, regionTop: region.top,
                                 regionHeight: max(0, region.bottom - region.top), lanes: lanes,
                                 density: density, deduplicate: deduplicate,
                                 fontSize: CGFloat(fontSizeSetting), opacity: CGFloat(opacitySetting))
                .frame(width: g.size.width, height: g.size.height)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 保存到相册

enum DYSaver {
    enum SaveError: LocalizedError {
        case denied, noURL
        var errorDescription: String? {
            switch self {
            case .denied: "没有相册权限：设置 → 抖多 → 照片 → 允许添加"
            case .noURL: "这条没有可下载的地址"
            }
        }
    }

    static func save(_ a: DYAweme, fromOfflineLibrary: Bool = false) async throws {
        let st = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard st == .authorized || st == .limited else { throw SaveError.denied }
        if fromOfflineLibrary {
            guard let file = DYOfflineVideoStore.localURL(a.id) else { throw SaveError.noURL }
            try await saveVideo(file)
            return
        }
        if !a.images.isEmpty {
            var datas: [Data] = []
            for s in a.images { if let u = URL(string: s) { datas.append(try await download(u)) } }
            try await PHPhotoLibrary.shared().performChanges {
                for d in datas { PHAssetCreationRequest.forAsset().addResource(with: .photo, data: d, options: nil) }
            }
            return
        }
        guard let s = a.play, let u = URL(string: s) else { throw SaveError.noURL }
        let data = try await download(u)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dd-\(a.id).mp4")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try await saveVideo(file)
    }

    private static func saveVideo(_ file: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: file, options: nil)
        }
    }

    private static func download(_ u: URL) async throws -> Data {
        var r = URLRequest(url: u)
        DYMedia.headers.forEach { r.setValue($1, forHTTPHeaderField: $0) }
        let (d, resp) = try await URLSession.shared.data(for: r)
        if let h = resp as? HTTPURLResponse, h.statusCode >= 400 { throw DYError.bad("下载失败 HTTP \(h.statusCode)") }
        return d
    }
}

// MARK: - 封面网格（搜索 / 我的 / 作者）

/// 只有传了刷新动作才挂 .refreshable：作者页等没有刷新的列表不出现下拉转圈
private struct DYOptionalRefresh: ViewModifier {
    let action: (() async -> Void)?
    func body(content: Content) -> some View {
        if let action { content.refreshable { await action() } } else { content }
    }
}

struct DYGrid: View {
    let items: [DYAweme]
    let hasMore: Bool
    let loading: Bool
    let error: String?
    let onLoadMore: () -> Void
    let onOpen: (Int) -> Void
    var showsPlayCount = false
    /// 长按格子出的移除项（例如「移出稍后再看」）。两个都给了才有长按菜单。
    var removeTitle: String? = nil
    var onRemove: ((DYAweme) -> Void)? = nil
    /// 作者主页：刚刚看过的那条（同抖音：格子上标「刚刚看过」，不在屏上时底部给一键定位）
    var focusID: String? = nil
    /// 传了就支持下拉刷新（系统下拉转圈，等它返回才收起）
    var onRefresh: (() async -> Void)? = nil
    /// 批量管理：非 nil 时进入多选，点格子切换勾选，不再打开播放
    var selection: Binding<Set<String>>? = nil
    /// 自己的作品：长按「发到壁纸广场」；shared 里的作品带标记
    var onPlaza: ((DYAweme) -> Void)? = nil
    var shared: Set<String> = []
    /// 搜索用：只有用户手指拖动过、且底部进入可视区才翻页（不在列表刚出来时自动拉下一页）
    var loadOnlyOnUserScroll = false
    private let cols = [GridItem(.adaptive(minimum: 140), spacing: 2)]
    @State private var focusVisible = false
    @State private var userScrolled = false

    @ViewBuilder
    private func gridButton(_ i: Int, _ a: DYAweme) -> some View {
        let button = Button {
            if let selection {
                if selection.wrappedValue.contains(a.id) { selection.wrappedValue.remove(a.id) } else { selection.wrappedValue.insert(a.id) }
            } else { onOpen(i) }
        } label: {
            cell(a).overlay(alignment: .topLeading) {
                if let selection {
                    let on = selection.wrappedValue.contains(a.id)
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.title3).symbolRenderingMode(.palette)
                        .foregroundStyle(.white, on ? Color.pink : Color.black.opacity(0.35))
                        .padding(6)
                        .accessibilityIdentifier(on ? "douyin.grid.selected" : "douyin.grid.unselected")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if shared.contains(a.id) {
                    Image(systemName: "photo.stack.fill").font(.caption).foregroundStyle(.white)
                        .padding(5).background(.black.opacity(0.45), in: Circle()).padding(6)
                        .accessibilityLabel("已发到壁纸广场")
                }
            }
        }
            .buttonStyle(.plain)
            .accessibilityIdentifier("douyin.grid.item.\(a.id)")
            .id(a.id)
            .onAppear { if a.id == focusID { focusVisible = true } }
            .onDisappear { if a.id == focusID { focusVisible = false } }
        // 进出多选时外层结构不能变：换分支后格子还留着旧的点击动作，会直接打开作品。多选时只把菜单清空
        if let onRemove, let removeTitle {
            button.contextMenu {
                if selection == nil {
                    Button(removeTitle, systemImage: "minus.circle", role: .destructive) { onRemove(a) }
                        .accessibilityIdentifier("douyin.grid.remove")
                }
            }
        } else if let onPlaza {
            button.contextMenu {
                if selection == nil {
                    Button(a.limited == true ? "未公开，不能发到壁纸广场" : "发到壁纸广场", systemImage: "photo.stack") { onPlaza(a) }
                        .disabled(a.limited == true)
                        .accessibilityIdentifier("douyin.grid.plaza")
                }
            }
        } else {
            button
        }
    }

    var body: some View {
        // 底部哨兵只在真正滚进可视区时才翻页：ScrollView 的非惰性子视图会立刻 onAppear，
        // 直接 onAppear 会一页接一页把作者作品全拉下来。
        GeometryReader { outer in
          ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: cols, spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, a in
                        gridButton(i, a)
                    }
                }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(24)
                } else if loading {
                    ProgressView().tint(.primary).padding(24)
                } else if items.isEmpty {
                    Text("这里还没有内容").font(.footnote).foregroundStyle(.secondary).padding(40)
                } else if hasMore {
                    Color.clear
                        .frame(height: 40)
                        .background(
                            GeometryReader { g in
                                Color.clear.preference(key: DYBottomYKey.self, value: g.frame(in: .named("ddgrid")).minY)
                            }
                        )
                }
            }
            .coordinateSpace(name: "ddgrid")
            .modifier(DYOptionalRefresh(action: onRefresh))
            .onPreferenceChange(DYBottomYKey.self) { y in
                guard y < outer.size.height - 16 else { return }
                if loadOnlyOnUserScroll {
                    guard userScrolled else { return }
                    userScrolled = false
                }
                onLoadMore()
            }
            .onScrollPhaseChange { _, phase in
                if loadOnlyOnUserScroll, phase == .interacting { userScrolled = true }
            }
            .overlay(alignment: .bottom) {
                if let focusID, !focusVisible, items.contains(where: { $0.id == focusID }) {
                    Button {
                        withAnimation(.snappy) { proxy.scrollTo(focusID, anchor: .center) }
                        DYLiveModel.log("DDAUTHOR jump-to-recent id=\(focusID)")
                    } label: {
                        Label("定位到刚刚看过", systemImage: "scope")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 16).padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityIdentifier("douyin.author.jumpRecent")
                }
            }
            .animation(.snappy, value: focusVisible)
          }
        }
    }

    private func cell(_ a: DYAweme) -> some View {
        Color.black.opacity(0.4)
            .aspectRatio(3/4, contentMode: .fit)
            .overlay {
                CachedAsyncImage(url: a.cover.flatMap(URL.init(string:))) { img in img.resizable().scaledToFill() }
                    placeholder: { Color.white.opacity(0.06) }
            }
            .clipped()
            .overlay {
                if a.id == focusID {
                    Rectangle().strokeBorder(Color.white.opacity(0.9), lineWidth: 2)
                }
            }
            .overlay(alignment: .topLeading) {
                if a.id == focusID {
                    Text("刚刚看过")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.black.opacity(0.6), in: .rect(cornerRadius: 4))
                        .padding(5)
                        .accessibilityIdentifier("douyin.grid.recent")
                }
            }
            .overlay(alignment: .topTrailing) {
                if !a.images.isEmpty {
                    Image(systemName: "photo.on.rectangle").font(.caption).foregroundStyle(.white).padding(6)
                        .shadow(radius: 2)
                }
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    if !a.desc.isEmpty {
                        Text(a.desc).font(.caption2).lineLimit(2)
                    }
                    Label(showsPlayCount ? a.stats.play.map(DYFormat.count) ?? "—" : DYFormat.count(a.stats.digg),
                          systemImage: showsPlayCount ? "play" : "heart")
                        .font(.caption2.weight(.semibold))
                        .accessibilityLabel(showsPlayCount ? "播放量 \(a.stats.play.map(String.init) ?? "未提供")" : "点赞量 \(a.stats.digg)")
                        .accessibilityIdentifier(showsPlayCount ? "douyin.grid.playCount" : "douyin.grid.likeCount")
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 2)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom))
            }
            .clipped()
            .contentShape(Rectangle())
    }
}

private struct DYBottomYKey: PreferenceKey {
    static var defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}

// MARK: - 列表播放器（从网格点进来，上下滑接着看）

/// Lives with the presentation request so a window transfer can remount the
/// player without restoring the original grid selection or losing progress.
@Observable @MainActor
final class DYListPlayback {
    var items: [DYAweme]
    var currentID: String?
    var resume: [String: Double] = [:]
    var liked: Set<String>
    var collected: Set<String>
    var loadingMore = false
    var loadingOlder = false
    @ObservationIgnored private var offlineCheckpoint: DYOfflineVideoStore.PlaybackCheckpoint?

    init(items: [DYAweme], start: Int) {
        self.items = items
        currentID = items.indices.contains(start) ? items[start].id : items.first?.id
        var initialLiked = Set(items.filter { $0.userDigged == 1 }.map(\.id))
        for (id, value) in DYLikeSyncCenter.shared.overrides {
            if value { initialLiked.insert(id) } else { initialLiked.remove(id) }
        }
        liked = initialLiked
        collected = Set(items.filter { $0.isCollect == 1 }.map(\.id))
    }

    func mergeIncoming(_ incoming: [DYAweme], prepend: Bool) {
        let seen = Set(items.map(\.id))
        let fresh = incoming.filter { !seen.contains($0.id) }
        guard !fresh.isEmpty else { return }
        for item in fresh {
            if DYLikeSyncCenter.shared.overrides[item.id] ?? (item.userDigged == 1) {
                liked.insert(item.id)
            }
            if item.isCollect == 1 { collected.insert(item.id) }
        }
        if prepend {
            items.insert(contentsOf: fresh, at: 0)
        } else {
            items.append(contentsOf: fresh)
        }
    }

    func applyExternalLikeChange(_ change: DYLikeChange?) {
        guard let change else { return }
        if change.liked { liked.insert(change.id) } else { liked.remove(change.id) }
        if let index = items.firstIndex(where: { $0.id == change.id }) {
            items[index].userDigged = change.liked ? 1 : 0
        }
    }

    func restoreOfflineCheckpoint(_ checkpoint: DYOfflineVideoStore.PlaybackCheckpoint) {
        offlineCheckpoint = checkpoint
        resume[checkpoint.id] = checkpoint.seconds
    }

    func updateOfflineItems(_ saved: [DYAweme]) {
        let oldIDs = Set(items.map(\.id))
        let oldIndex = items.firstIndex { $0.id == currentID } ?? 0
        let newItems = saved.filter { !oldIDs.contains($0.id) }
        liked.formUnion(newItems.filter { $0.userDigged == 1 }.map(\.id))
        collected.formUnion(newItems.filter { $0.isCollect == 1 }.map(\.id))
        items = saved
        if !saved.contains(where: { $0.id == currentID }) {
            currentID = saved.isEmpty ? nil : saved[min(oldIndex, saved.count - 1)].id
        }
    }

    func saveOfflineCheckpoint(_ id: String, seconds: Double, periodic: Bool = false) {
        guard id == currentID, seconds.isFinite, seconds >= 0 else { return }
        let checkpoint = DYOfflineVideoStore.PlaybackCheckpoint(id: id, seconds: seconds)
        if let previous = offlineCheckpoint, previous.id == id,
           abs(previous.seconds - seconds) < (periodic ? 5 : 0.10) { return }
        if DYOfflineVideoStore.saveCheckpoint(checkpoint) { offlineCheckpoint = checkpoint }
    }
}

struct DYListPlayer: View {
    @State private var searchSession: DYSearchSession?
    @State private var searchIsSplit = false
    let bridge: DouyinBridge
    let title: String
    @State private var playback: DYListPlayback
    /// 滚动位置单独一个状态：直接绑 currentID 的话，SwiftUI 在下一条滑过中线时就把它设成当前条并开播，
    /// 画面还在往上走就已经出声了。当前条只在收尾动画停住时（DYPagingSpeedBridge.didSettle）才切。
    @State private var scrollPos: String?
    let loadMore: (() async -> [DYAweme])?
    let loadOlder: (() async -> [DYAweme])?
    let onAuthor: (DYAweme) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var preloader = DYPreloader()
    @State private var showComments = false
    @State private var toast: String?
    @State private var showSettings = false
    @State private var web: DYWebTarget?
    /// 从消息点评论进来：自动开评论区并定位那条评论
    let commentFocus: DYCommentFocus?
    /// 信息里点开的分享视频：关掉时彻底收掉声音（播放器、音频引擎、音频会话）
    let hardStopOnDismiss: Bool
    /// 打开时外面已经盖了几层遮罩（信息页 / 我的）：这个播放器就在那一层之上，可以照常播
    @State private var coverLevel = DDPlayback.shared.coverDepth
    /// 点头像时作者页由播放器自己弹在上面。播放器是全屏页：交给底下的页面弹，会被播放器盖住，
    /// 要返回关掉播放器后才看到
    let presentsAuthor: Bool
    @State private var authorSheet: DYAweme.Author?
    let offlineLibrary: Bool
    @State private var networkIsOffline = false
    @State private var failedOfflineVideos: Set<String> = []
    @State private var userScrolling = false
    @State private var scrollEndTask: Task<Void, Never>?
    /// 自己在 DYImmersiveState.listPages 里的登记号
    @State private var pageID = UUID()
    @AppStorage(DYDuoStatusPrefs.barImmersiveHideKey) private var barImmersiveHide = false

    init(bridge: DouyinBridge, title: String, items: [DYAweme], start: Int,
         loadMore: (() async -> [DYAweme])? = nil, onAuthor: @escaping (DYAweme) -> Void,
         commentFocus: DYCommentFocus? = nil, hardStopOnDismiss: Bool = false, presentsAuthor: Bool = false) {
        self.init(bridge: bridge, title: title, playback: DYListPlayback(items: items, start: start),
                  loadMore: loadMore, onAuthor: onAuthor, commentFocus: commentFocus,
                  hardStopOnDismiss: hardStopOnDismiss, presentsAuthor: presentsAuthor)
    }

    init(bridge: DouyinBridge, title: String, playback: DYListPlayback,
         loadMore: (() async -> [DYAweme])? = nil, loadOlder: (() async -> [DYAweme])? = nil,
         onAuthor: @escaping (DYAweme) -> Void,
         commentFocus: DYCommentFocus? = nil, hardStopOnDismiss: Bool = false, presentsAuthor: Bool = false,
         offlineLibrary: Bool = false) {
        self.bridge = bridge; self.title = title
        self.presentsAuthor = presentsAuthor
        self.commentFocus = commentFocus
        self.offlineLibrary = offlineLibrary
        _networkIsOffline = State(initialValue: offlineLibrary && DYOfflineDownloads.shared.isOffline)
        self.hardStopOnDismiss = hardStopOnDismiss
        _showComments = State(initialValue: commentFocus != nil)
        _playback = State(initialValue: playback)
        self.loadMore = loadMore
        self.loadOlder = loadOlder
        self.onAuthor = onAuthor
    }

    private var current: DYAweme? { playback.items.first { $0.id == playback.currentID } }
    private var allowsOnlineActions: Bool { !offlineLibrary || !networkIsOffline }

    private var twoFingerEnabled: Bool {
        DYImmersiveState.shared.listPages.last == pageID
            && searchSession == nil && !showSettings && web == nil && authorSheet == nil
    }

    /// 双指滑动：上开作者主页，下进出沉浸；这里没有分类，左右不响应
    private func handleTwoFinger(_ dir: DYTwoFingerSwipe.Direction) {
        let act = DYTwoFingerSwipe.action(dir, authorOpen: false, current: DYTab.recommend, order: [.recommend],
                                          choice: DYTwoFingerSwipe.choice(for: dir))
        DYLiveModel.log("DDTWO dir=\(dir) act=\(act) screen=list")
        switch act {
        case .openAuthor:
            guard let item = current, requireConnection() else { return }
            showComments = false
            if presentsAuthor { openAuthor(item.author) } else { onAuthor(item) }
        case .toggleImmersive:
            withAnimation(.easeOut(duration: 0.2)) { DYImmersiveState.shared.listOn.toggle() }
        case .toggleComments:
            if requireConnection() { showComments.toggle() }
        case .closeAuthor, .switchTab, .none: break
        }
    }

    /// 直板机：设置里打开「沉浸时隐藏时间 / 电池」才藏
    private var hidesStatusBar: Bool {
        !DYDuoMetrics.isDuoHardware && barImmersiveHide && DYImmersiveState.shared.listOn && !DYPlaybackVisibility.shared.paused
    }

    var body: some View {
        DYCommentPlayerLayout(bridge: bridge, aweme: current, showComments: $showComments, focus: commentFocus,
                              onBack: { dismiss() }, backIdentifier: offlineLibrary ? "offline.library.close" : "douyin.list.back",
                              allowsComments: allowsOnlineActions, allowsResidentComments: !offlineLibrary) { insets in
            ZStack(alignment: .topLeading) {
                Color.ddBackground.ignoresSafeArea()
                pager(insets)
                if let t = toast {
                    Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(.black.opacity(0.62)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                }
            }
        }
        // 左缘右滑返回上一层（博主主页 / 我的 / 搜索结果 / 消息里点开的视频）
        .dyEdgeBack(enabled: searchSession == nil) { dismiss() }
        .dyTwoFingerSwipe(enabled: twoFingerEnabled) { handleTwoFinger($0) }
        .statusBarHidden(hidesStatusBar)
        .onAppear {
            DYImmersiveState.shared.listOn = false
            DYImmersiveState.shared.listPages.removeAll { $0 == pageID }
            DYImmersiveState.shared.listPages.append(pageID)
        }
        .onDisappear {
            DYImmersiveState.shared.listOn = false
            DYImmersiveState.shared.listPages.removeAll { $0 == pageID }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(offlineLibrary ? "offline.library.content" : "douyin.list.player")
        .accessibilityValue(playback.currentID ?? "")
        .accessibilityAction(.escape) { dismiss() }
        #if DEBUG
        .overlay(alignment: .topLeading) {
            Text(playback.currentID ?? "-")
                .font(.caption2).opacity(0.01)
                .accessibilityIdentifier(offlineLibrary ? "offline.library.currentID" : "douyin.list.currentID")
                .allowsHitTesting(false)
        }
        #endif
        .modifier(DYSearchPresentation(bridge: bridge, session: $searchSession, isSplit: $searchIsSplit,
                                      onOpen: { showComments = false }))
        .onChange(of: showComments) { _, shown in if shown { searchSession = nil } }
        // Full-screen works own their chrome; do not inherit the author split
        // pane's hidden rail or the home page's pinned header.
        .environment(\.duoSystemBars, true)
        .environment(\.duoCleanScreen, false)
        .environment(\.duoInlineVideoNavigation, false)
        .environment(\.ddCoverLevel, offlineLibrary ? 0 : coverLevel)
        .onReceive(DYOfflineDownloads.shared.$isOffline.removeDuplicates()) { offline in
            guard offlineLibrary else { return }
            networkIsOffline = offline
            if offline { showComments = false }
        }
        .onChange(of: playback.currentID) { old, new in
            if new == nil, let old, playback.items.contains(where: { $0.id == old }) {
                playback.currentID = old
                return
            }
            guard let i = playback.items.firstIndex(where: { $0.id == new }) else { return }
            if offlineLibrary {
                let id = playback.items[i].id
                scrollPos = id
                playback.saveOfflineCheckpoint(id, seconds: playback.resume[id] ?? 0)
                return
            }
            preloader.update(playback.items, current: i)
            noteItemsWatched(playback.items)
            // 不再预解首帧：界面已不用首帧图顶替，省 CPU 和解码
            loadOlderIfNeeded(around: i)
            if i >= playback.items.count - 4, let loadMore, !playback.loadingMore {
                playback.loadingMore = true
                Task {
                    let more = await loadMore()
                    playback.mergeIncoming(more, prepend: false)
                    noteItemsWatched(more)
                    playback.loadingMore = false
                }
            }
        }
        .onAppear {
            if !offlineLibrary, let i = playback.items.firstIndex(where: { $0.id == playback.currentID }) {
                preloader.update(playback.items, current: i)
                noteItemsWatched(playback.items)
                loadOlderIfNeeded(around: i)
            }
        }
        .onReceive(DYLikeSyncCenter.shared.$lastChange) { change in
            playback.applyExternalLikeChange(change)
        }
        .onDisappear {
            scrollEndTask?.cancel()
            preloader.clear()
            if hardStopOnDismiss {
                // 关掉分享视频：播放器拆掉的同时，把音频引擎和会话一并停掉，
                // 否则无缝音频引擎还在出声（以前返回后声音继续响）
                DDAudioEngineHub.shared.pauseAll()
                DYLiveModel.log("DDSHAREPLAY close hard-stop")
            }
        }
        .environment(\.dyOpenSettings, { if !offlineLibrary { showSettings = true } })
        .modifier(DYPlazaHost(isRoot: false))
        // 评论区点头像 / 昵称：先收评论（底部弹层是全屏覆盖），等它退场再开作者主页，否则主页弹不出来
        .environment(\.dyOpenCommentAuthor, { a in
            guard requireConnection() else { return }
            let wasShowing = showComments
            showComments = false
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasShowing ? 0.35 : 0)) { openAuthor(a) }
        })
        .sheet(isPresented: $showSettings, onDismiss: { DDPlayback.shared.releaseCover() }) {
            DYSettingsScreen()
                .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }   // 设置页也停掉视频
        }
        .fullScreenCover(item: $web) { t in DouyinWebScreen(start: t.url) }
        .modifier(DYCollectPromptHost(owner: .list))
        .sheet(item: $authorSheet, onDismiss: { if !offlineLibrary { DDPlayback.shared.releaseCover() } }) { a in
            NavigationStack {
                DYAuthorScreen(bridge: bridge, author: a, onWeb: { url in
                    authorSheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { web = DYWebTarget(url: url) }
                })
            }
            .onAppear { if !offlineLibrary { DDPlayback.shared.pauseAll(reason: .cover) } }
        }
    }

    @ViewBuilder private func pager(_ insets: EdgeInsets) -> some View {
        @Bindable var playback = playback
        if offlineLibrary {
            DYFeedPager(items: playback.items, currentID: $playback.currentID, scrollID: $scrollPos,
                        userScrolling: $userScrolling, scrollEndTask: $scrollEndTask) { item, _ in
                page(item, insets: insets)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("offline.library.player")
        } else {
            ScrollView(.vertical) {
                DYPagerStack(items: playback.items, currentID: playback.currentID, page: { item in
                    page(item, insets: insets)
                })
                .scrollTargetLayout()
                .background(DYPagingSpeedBridge(ids: playback.items.map(\.id), currentID: $playback.currentID))
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $scrollPos, anchor: .center)
            .onAppear { scrollPos = playback.currentID }
            .onChange(of: playback.currentID) { _, new in if scrollPos != new { scrollPos = new } }
            .scrollIndicators(.hidden)
            .ignoresSafeArea()
        }
    }

    @ViewBuilder private func page(_ item: DYAweme, insets: EdgeInsets) -> some View {
        let video = DYVideoPage(
            item: item, isCurrent: item.id == playback.currentID && (!offlineLibrary || (authorSheet == nil && web == nil)),
            insets: insets, resume: playback.resume[item.id],
            liked: playback.liked.contains(item.id), collected: playback.collected.contains(item.id),
            onLike: { toggleLike(item.id, force: nil) }, onCollect: { toggleCollect(item.id) },
            onDoubleTap: { toggleLike(item.id, force: true) },
            onComments: { if requireConnection() { showComments.toggle() } },
            onSearch: { if requireConnection() {
                DYSearchSession.transition { showComments = false; searchSession = DYSearchSession(context: item) }
            } },
            onAuthor: { if requireConnection() {
                if presentsAuthor { openAuthor(item.author) } else { onAuthor(item) }
            } },
            onSavePosition: {
                guard $0.isFinite, $0 >= 0 else { return }
                playback.resume[item.id] = $0
                if offlineLibrary { playback.saveOfflineCheckpoint(item.id, seconds: $0) }
            },
            preloader: preloader, bridge: allowsOnlineActions ? bridge : nil, onToast: { show($0) },
            moreExtras: offlineLibrary ? AnyView(EmptyView()) : AnyView(Section { DYSettingsButton() }),
            onEnded: { playNext(after: item.id) }
        )
        if offlineLibrary {
            video.environment(\.dyOfflineVideoPlayback,
                DYOfflinePlaybackContext(id: item.id, localOnly: true,
                    position: playback.items.firstIndex { $0.id == item.id }.map { $0 + 1 },
                    total: playback.items.count, onFailure: { skipFailedOfflineVideo(item.id) }, inLibrary: true,
                    onPositionUpdate: { playback.saveOfflineCheckpoint(item.id, seconds: $0, periodic: true) },
                    onlineActionsAllowed: allowsOnlineActions))
        } else {
            video
        }
    }

    private func requireConnection() -> Bool {
        guard allowsOnlineActions else { show("联网后可用"); return false }
        return true
    }

    private func skipFailedOfflineVideo(_ id: String) {
        guard playback.currentID == id else { return }
        failedOfflineVideos.insert(id)
        let playable = nextOfflineVideo(after: id)
        if let playable { advance(from: id, to: playable.id) }
        else { show("这个离线视频无法播放") }
    }

    private func nextOfflineVideo(after id: String) -> DYAweme? {
        guard let i = playback.items.firstIndex(where: { $0.id == id }) else { return nil }
        return playback.items.dropFirst(i + 1).first {
            !failedOfflineVideos.contains($0.id) && DYOfflineVideoStore.localURL($0.id) != nil
        }
    }

    /// 「自动连播」打开时播完切下一条；到尾部先拉下一页
    /// 自动连播翻页带滑动动画；分页代理没接上时退回直接切
    private func advance(from: String, to: String) {
        if !DYPagerAdvance.request(from: from, to: to) { withAnimation { playback.currentID = to } }
    }

    /// 这个播放器里的视频（搜索结果、作者作品等）不是推荐流的「待看」：缓存入库时就记成已看，
    /// 下次启动不会被当成秒开池塞回推荐。
    private func noteItemsWatched(_ list: [DYAweme]) {
        guard !offlineLibrary else { return }
        let ids = list.map(\.id)
        Task { await DYVideoCache.shared.markListWatched(ids) }
    }

    @MainActor private func loadOlderIfNeeded(around i: Int) {
        guard !offlineLibrary, i <= 3, let loadOlder, !playback.loadingOlder else { return }
        playback.loadingOlder = true
        Task {
            let older = await loadOlder()
            playback.mergeIncoming(older, prepend: true)
            playback.loadingOlder = false
        }
    }

    private func playNext(after id: String) {
        if offlineLibrary {
            guard playback.currentID == id else { return }
            if let next = nextOfflineVideo(after: id) { advance(from: id, to: next.id) }
            return
        }
        guard let i = playback.items.firstIndex(where: { $0.id == id }) else { return }
        if i + 1 < playback.items.count { advance(from: id, to: playback.items[i + 1].id); return }
        guard let loadMore, !playback.loadingMore else { return }
        playback.loadingMore = true
        Task {
            let more = await loadMore()
            playback.mergeIncoming(more, prepend: false)
            playback.loadingMore = false
            if let j = playback.items.firstIndex(where: { $0.id == id }), j + 1 < playback.items.count {
                advance(from: id, to: playback.items[j + 1].id)
            }
        }
    }

    /// 作品被作者隐藏时没有完整作者资料：有 sec_uid 直接开，只有 uid 的先补 sec_uid，补不到才提示
    private func openAuthor(_ author: DYAweme.Author) {
        if author.secUid?.isEmpty == false { authorSheet = author; return }
        Task { @MainActor in
            if let resolved = await bridge.resolveAuthorSec(author) {
                DYLiveModel.log("DDAUTHOR resolved sec by uid")
                authorSheet = resolved
            } else {
                DYLiveModel.log("DDAUTHOR resolve sec failed uid=\(author.uid?.isEmpty == false) name=\(!author.name.isEmpty)")
                show("暂时无法获取作者信息")
            }
        }
    }

    private func show(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if toast == s { toast = nil } }
    }

    private func toggleLike(_ id: String, force: Bool?) {
        guard requireConnection() else { return }
        let has = playback.liked.contains(id), want = force ?? !has
        guard want != has else { return }
        let index = playback.items.firstIndex(where: { $0.id == id })
        let item = index.map { playback.items[$0] }
        let previousDigged = item?.userDigged
        if want { playback.liked.insert(id) } else { playback.liked.remove(id) }
        if let index { playback.items[index].userDigged = want ? 1 : 0 }
        func revert(_ message: String) {
            if want { playback.liked.remove(id) } else { playback.liked.insert(id) }
            if let i = playback.items.firstIndex(where: { $0.id == id }) { playback.items[i].userDigged = previousDigged }
            show(message)
        }
        Task {
            do {
                switch try await bridge.digg(id, like: want, itemType: item?.diggItemType ?? 0) {
                case .ok:
                    let latest = playback.items.first(where: { $0.id == id }) ?? item
                    DYLikeSyncCenter.shared.record(id: id, item: latest, liked: want)
                case .notLoggedIn:
                    revert("抖音未登录：菜单 → 网页版 / 登录")
                case .failed(let why):
                    revert("点赞失败：\(why)")
                }
            } catch {
                revert("点赞失败：\(error.localizedDescription)")
            }
        }
    }

    private func toggleCollect(_ id: String) {
        guard requireConnection() else { return }
        let want = !playback.collected.contains(id)
        if want { playback.collected.insert(id) } else { playback.collected.remove(id) }
        Task {
            let r = try? await bridge.favorite(id, add: want)
            if case .ok = r {
                if want { DYCollectPrompt.shared.show(id, owner: .list) } else { show("已取消收藏") }
                return
            }
            if want { playback.collected.remove(id) } else { playback.collected.insert(id) }
            show("收藏失败")
        }
    }
}

// MARK: - 全局喜欢同步状态与缓存协调

// BEGIN DYLikeSync
protocol DYLikeSyncItem {
    var id: String { get }
    var userDigged: Int? { get set }
}

/// 跨页面点赞状态机：维护会话内红心覆盖、乐观置顶队列与取消喜欢抑制窗口（TTL 45s）。
struct DYLikeSyncState<Item: DYLikeSyncItem> {
    typealias Page = (items: [Item], cursor: String, hasMore: Bool)

    private(set) var overrides: [String: Bool] = [:]
    private(set) var pendingAddOrder: [String] = []
    private(set) var pendingAdds: [String: (item: Item, at: Date)] = [:]
    private(set) var pendingRemovals: [String: Date] = [:]
    private(set) var needsLikePageSync = false
    let pendingTTL: TimeInterval

    init(pendingTTL: TimeInterval = 45) {
        self.pendingTTL = pendingTTL
    }

    mutating func reset() {
        overrides.removeAll()
        pendingAddOrder.removeAll()
        pendingAdds.removeAll()
        pendingRemovals.removeAll()
        needsLikePageSync = false
    }

    mutating func record(id: String, item: Item?, liked: Bool, now: Date = Date()) {
        overrides[id] = liked
        if liked {
            pendingRemovals.removeValue(forKey: id)
            if var likedItem = item {
                likedItem.userDigged = 1
                pendingAddOrder.removeAll { $0 == id }
                pendingAddOrder.insert(id, at: 0)
                pendingAdds[id] = (likedItem, now)
            }
            needsLikePageSync = true
        } else {
            pendingAddOrder.removeAll { $0 == id }
            pendingAdds.removeValue(forKey: id)
            pendingRemovals[id] = now
        }
    }

    mutating func pruneExpired(now: Date = Date()) {
        let expiredAdds = Set(pendingAdds.compactMap { now.timeIntervalSince($0.value.at) > pendingTTL ? $0.key : nil })
        if !expiredAdds.isEmpty {
            pendingAddOrder.removeAll { expiredAdds.contains($0) }
            for id in expiredAdds { pendingAdds.removeValue(forKey: id) }
        }
        for (id, at) in pendingRemovals where now.timeIntervalSince(at) > pendingTTL {
            pendingRemovals.removeValue(forKey: id)
        }
    }

    func activePendingAdds(now: Date = Date()) -> [Item] {
        pendingAddOrder.compactMap { id in
            guard let entry = pendingAdds[id], now.timeIntervalSince(entry.at) <= pendingTTL else { return nil }
            return entry.item
        }
    }

    func isRemoved(_ id: String, now: Date = Date()) -> Bool {
        pendingRemovals[id].map { now.timeIntervalSince($0) <= pendingTTL } ?? false
    }

    mutating func project(items: [Item], now: Date = Date()) -> [Item] {
        pruneExpired(now: now)
        let adds = activePendingAdds(now: now)
        let addIDs = Set(adds.map(\.id))
        var result = adds
        result.reserveCapacity(adds.count + items.count)
        for var item in items where !isRemoved(item.id, now: now) && !addIDs.contains(item.id) {
            item.userDigged = 1
            result.append(item)
        }
        return result
    }

    mutating func filterPageItems(_ items: [Item], now: Date = Date()) -> [Item] {
        pruneExpired(now: now)
        let addIDs = Set(activePendingAdds(now: now).map(\.id))
        return items.compactMap { item in
            guard !isRemoved(item.id, now: now), !addIDs.contains(item.id) else { return nil }
            var copy = item
            copy.userDigged = 1
            return copy
        }
    }

    /// 主动刷新重置分页，但仍用近期已确认的操作过滤尚未同步的列表。
    mutating func reconcileFirstPage(server: Page, existing: Page, explicit: Bool, now: Date = Date()) -> Page {
        needsLikePageSync = false

        pruneExpired(now: now)
        for item in server.items where pendingAdds[item.id] != nil {
            pendingAdds.removeValue(forKey: item.id)
            pendingAddOrder.removeAll { $0 == item.id }
        }

        let remainingAdds = activePendingAdds(now: now)
        let remainingAddIDs = Set(remainingAdds.map(\.id))
        var mergedHead = remainingAdds
        for var item in server.items where !isRemoved(item.id, now: now) && !remainingAddIDs.contains(item.id) {
            item.userDigged = 1
            mergedHead.append(item)
        }

        // 已翻过后续分页时保留尾部条目与游标，不丢阅读进度。
        let keepTail = !explicit && existing.cursor != "0"
            && existing.cursor != server.cursor
            && !server.items.isEmpty
            && existing.items.count > server.items.count + remainingAddIDs.count
        if keepTail {
            var seen = Set(mergedHead.map(\.id))
            var combined = mergedHead
            for var item in existing.items.dropFirst(min(existing.items.count, server.items.count)) {
                guard !isRemoved(item.id, now: now), seen.insert(item.id).inserted else { continue }
                item.userDigged = 1
                combined.append(item)
            }
            return (combined, existing.cursor, existing.hasMore)
        }

        return (mergedHead, server.cursor, server.hasMore)
    }
}
// END DYLikeSync

extension DYAweme: DYLikeSyncItem {}

extension EnvironmentValues {
    @Entry var dyMineVisible = true
}

struct DYLikeChange {
    let id: String
    let liked: Bool
}

@MainActor
final class DYLikeSyncCenter: ObservableObject {
    static let shared = DYLikeSyncCenter()

    @Published private(set) var lastChange: DYLikeChange?
    private(set) var state = DYLikeSyncState<DYAweme>()
    private(set) var lastSyncedAt: Date?

    var overrides: [String: Bool] { state.overrides }
    var hasPendingAdds: Bool { !state.activePendingAdds().isEmpty }

    func record(id: String, item: DYAweme?, liked: Bool) {
        state.record(id: id, item: item, liked: liked)
        lastChange = DYLikeChange(id: id, liked: liked)
        DYSessionWatch.shared.noteWrite(liked ? "like" : "unlike")
        DYLiveModel.log("DDLIKESYNC record id=\(id) liked=\(liked) pendingAdds=\(state.activePendingAdds().count)")
    }

    func project(items: [DYAweme]) -> [DYAweme] {
        state.project(items: items)
    }

    func filterPageItems(_ items: [DYAweme]) -> [DYAweme] {
        state.filterPageItems(items)
    }

    func reconcileFirstPage(
        server: DYPagedModel.PagePayload,
        existing: DYPagedModel.PagePayload,
        explicit: Bool
    ) -> DYPagedModel.PagePayload {
        lastSyncedAt = Date()
        return state.reconcileFirstPage(server: server, existing: existing, explicit: explicit)
    }

    func reset(reason: String) {
        guard !state.overrides.isEmpty || !state.pendingAdds.isEmpty || !state.pendingRemovals.isEmpty
                || state.needsLikePageSync || lastChange != nil else { return }
        state.reset()
        lastSyncedAt = nil
        lastChange = nil
        DYLiveModel.log("DDLIKESYNC reset reason=\(reason)")
    }
}

// MARK: - 通用分页列表模型

@MainActor
final class DYPagedModel: ObservableObject {
    typealias PagePayload = (items: [DYAweme], cursor: String, hasMore: Bool)
    @Published var items: [DYAweme] = []
    @Published var loading = false
    @Published var error: String?
    @Published var hasMore = true
    private(set) var hasLoadedFirstPage = false
    private var cursor = "0"
    private let fetch: (String) async throws -> PagePayload
    private let reconcile: ((_ reqCursor: String, _ server: PagePayload, _ existing: PagePayload, _ explicit: Bool) -> PagePayload)?

    init(
        fetch: @escaping (String) async throws -> PagePayload,
        reconcile: ((_ reqCursor: String, _ server: PagePayload, _ existing: PagePayload, _ explicit: Bool) -> PagePayload)? = nil
    ) {
        self.fetch = fetch
        self.reconcile = reconcile
    }

    func reset() { items = []; cursor = "0"; hasMore = true; error = nil; hasLoadedFirstPage = false }

    /// 下拉刷新：重新拉第一页。拉到了才替换（旧内容先留着，失败也不清空页面）
    func refresh(explicit: Bool = true) async {
        while loading { try? await Task.sleep(for: .milliseconds(100)) }
        loading = true
        defer { loading = false }
        do {
            let r = try await fetch("0")
            let playable = r.items.filter { $0.play != nil || !$0.images.isEmpty }
            let serverHasMore = r.hasMore && !r.items.isEmpty && r.cursor != "0"
            hasLoadedFirstPage = true
            if let reconcile {
                let next = reconcile("0", (playable, r.cursor, serverHasMore), (items, cursor, hasMore), explicit)
                items = next.items
                cursor = next.cursor
                hasMore = next.hasMore
            } else {
                items = playable
                hasMore = serverHasMore
                cursor = r.cursor
            }
            error = nil
        } catch {
            if items.isEmpty { self.error = error.localizedDescription }
            DYLiveModel.log("DDMINE refresh err " + error.localizedDescription)
        }
    }

    @discardableResult
    func loadMore() async -> [DYAweme] {
        guard !loading, hasMore else { return [] }
        let reqCursor = cursor
        loading = true
        defer { loading = false }
        do {
            let r = try await fetch(reqCursor)
            let playable = r.items.filter { $0.play != nil || !$0.images.isEmpty }
            let serverHasMore = r.hasMore && !r.items.isEmpty && r.cursor != reqCursor
            if reqCursor == "0", !hasLoadedFirstPage, let reconcile {
                hasLoadedFirstPage = true
                let next = reconcile("0", (playable, r.cursor, serverHasMore), (items, cursor, hasMore), false)
                items = next.items
                cursor = next.cursor
                hasMore = next.hasMore
                error = nil
                return next.items
            }
            if reqCursor == "0" { hasLoadedFirstPage = true }
            let seen = Set(items.map(\.id))
            let candidates = reconcile?(reqCursor, (playable, r.cursor, serverHasMore), (items, cursor, hasMore), false).items ?? playable
            let fresh = candidates.filter { !seen.contains($0.id) }
            items.append(contentsOf: fresh)
            hasMore = serverHasMore
            cursor = r.cursor
            error = nil
            return fresh
        } catch {
            self.error = error.localizedDescription
            hasMore = false
            return []
        }
    }
}

@MainActor
struct DYListTarget: Identifiable {
    let id = UUID()
    let title: String
    let model: DYPagedModel?
    let playback: DYListPlayback

    init(title: String, items: [DYAweme], start: Int, model: DYPagedModel?) {
        self.title = title
        self.model = model
        playback = DYListPlayback(items: items, start: start)
    }
}

// MARK: - 搜索

struct DYSearchScreen: View {
    let bridge: DouyinBridge
    let onAuthor: (DYAweme) -> Void
    private let onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var state: DYSearchSession
    @State private var open: DYListTarget?

    init(bridge: DouyinBridge, onAuthor: @escaping (DYAweme) -> Void, initialQuery: String = "",
         session: DYSearchSession? = nil, onClose: (() -> Void)? = nil) {
        self.bridge = bridge
        self.onAuthor = onAuthor
        self.onClose = onClose
        _state = State(initialValue: session ?? DYSearchSession(query: initialQuery))
    }

    @FocusState private var focused: Bool
    @Environment(\.dySearchInSplitPane) private var edgeIsSplitDivider
    @Environment(\.dyOpenLiveRoom) private var openLiveRoom
    @AppStorage("douyin_search_history_v1") private var historyRaw = ""

    private var history: [String] { historyRaw.split(separator: "\n").map(String.init) }
    /// 搜索历史默认只露 6 条，多了点「展开」
    @State private var historyExpanded = false
    private static let historyFold = 6

    var body: some View {
        NavigationStack {
            searchContent
                .modifier(DYSearchBackToolbar(onBack: { if let onClose { onClose() } else { dismiss() } }))
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        }
        // 左缘右滑返回；Duo 内屏左右分栏时搜索在右半屏，左缘是分界线，不挂
        .dyEdgeBack(enabled: !edgeIsSplitDivider) { if let onClose { onClose() } else { dismiss() } }
    }

    private var searchContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Color.primary.opacity(0.6))
                        .fixedSize().accessibilityHidden(true)
                    TextField("", text: $state.keyword, prompt: Text(state.hint ?? "搜索视频").foregroundStyle(Color.primary.opacity(0.45)))
                        .foregroundStyle(Color.primary)
                        .focused($focused)
                        .submitLabel(.search)
                        .onSubmit { submit() }
                        .accessibilityIdentifier("douyin.search.field")
                    if !state.keyword.isEmpty {
                        Button { state.keyword = ""; state.lastRun = ""; state.model = nil; focused = true } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(Color.primary.opacity(0.5))
                        }
                        .accessibilityLabel("清空搜索")
                        .accessibilityIdentifier("douyin.search.clear")
                        .fixedSize()
                    }
                }
                .padding(.horizontal, 12).frame(height: 38)
                .background(Capsule().fill(Color.primary.opacity(0.12)))
                Button("搜索") { submit() }.foregroundStyle(Color.primary).font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("douyin.search.submit")
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18).padding(.bottom, 12)

            if state.model != nil {
                resultsSection
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if !state.suggestions.isEmpty && !state.keyword.isEmpty {
                            ForEach(state.suggestions) { s in
                                Button { state.keyword = s.word; run(s.word) } label: {
                                    HStack {
                                        Image(systemName: "magnifyingglass").foregroundStyle(Color.primary.opacity(0.45))
                                        Text(s.word).foregroundStyle(Color.primary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 16).padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        } else if !history.isEmpty {
                            HStack {
                                Text("搜索历史").font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary)
                                Spacer()
                                if history.count > Self.historyFold {
                                    Button {
                                        withAnimation(.snappy(duration: 0.2)) { historyExpanded.toggle() }
                                    } label: {
                                        HStack(spacing: 3) {
                                            Text(historyExpanded ? "收起" : "展开")
                                            Image(systemName: historyExpanded ? "chevron.up" : "chevron.down")
                                                .font(.system(size: 9, weight: .semibold))
                                        }
                                    }
                                    .font(.caption).foregroundStyle(Color.primary.opacity(0.6))
                                    .accessibilityIdentifier("douyin.search.history.expand")
                                    Text("·").font(.caption).foregroundStyle(Color.primary.opacity(0.3))
                                }
                                Button("清空") { historyRaw = ""; historyExpanded = false }.font(.caption).foregroundStyle(Color.primary.opacity(0.6))
                            }
                            .padding(16)
                            FlowTags(tags: historyExpanded ? history : Array(history.prefix(Self.historyFold))) { w in state.keyword = w; run(w) }
                                .padding(.horizontal, 16)
                        }
                        if !state.hot.isEmpty && (state.suggestions.isEmpty || state.keyword.isEmpty) {
                            hotSection
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .background(Color.ddBackground.ignoresSafeArea())
        .task {
            // 按点搜索时那条视频猜要搜的词（抖音给这条视频的相关搜索第一个），只放进搜索框当暗字
            guard state.hint == nil, state.initialQuery.isEmpty, let item = state.context else { return }
            let words = await bridge.relatedSearch(for: item)
            guard !Task.isCancelled, let first = words.first else { return }
            state.hint = first
            DYLiveModel.log("DDSEARCHHINT \(item.id.suffix(6)) n=\(words.count)")
        }
        .task {
            guard state.hot.isEmpty else { return }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_SEARCH_FIXTURE"] == "1" {
                state.hot = [DYHot(word: "开放之门：深圳", hot: 0, pos: nil),
                             DYHot(word: "手工敲虾到底有多好吃", hot: 11_103_000, pos: 1),
                             DYHot(word: "课本里的逍遥游有画面了", hot: 10_098_000, pos: 2),
                             DYHot(word: "解锁 APEC 限定寻宝路线", hot: 9_440_000, pos: 3),
                             DYHot(word: "油价下调 加满一箱油少花约26元", hot: 9_293_000, pos: 4)]
                return
            }
            #endif
            let result = await bridge.hotSearch()
            guard !Task.isCancelled else { return }
            state.hot = result
        }
        .onAppear {
            guard !state.initialized else { return }
            state.initialized = true
            if !state.initialQuery.isEmpty {
                run(state.initialQuery)
            } else { focused = true }
            #if DEBUG
            if let w = ProcessInfo.processInfo.environment["DOUDUO_SEARCHKW"] { run(w) }
            else if ProcessInfo.processInfo.environment["DOUDUO_SEARCHCAT"] == "1" { run("猫") }
            #endif
        }
        .task(id: state.keyword) {
            let value = state.keyword
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                state.suggestions = []; return
            }
            guard value != state.lastRun else { return }
            state.model = nil
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_SEARCH_FIXTURE"] == "1" { return }
            #endif
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            let result = await bridge.suggest(value)
            guard !Task.isCancelled else { return }
            state.suggestions = result
        }
        .fullScreenCover(item: $open, onDismiss: { state.presentsVideo = false }) { t in
            DYListPlayer(bridge: bridge, title: t.title, playback: t.playback,
                         loadMore: t.model.map { m in { await m.loadMore() } }, onAuthor: onAuthor, presentsAuthor: true)
        }
    }

    private var tabs: [DYSearchTab] {
        openLiveRoom == nil ? [.general, .video, .user] : DYSearchTab.allCases
    }

    /// 搜索结果：分类标签 + 细分词 + 当前分类的列表（官方同款排布）
    @ViewBuilder private var resultsSection: some View {
        VStack(spacing: 8) {
            DYSearchTabBar(tabs: tabs, selected: Binding(get: { state.tab }, set: { selectTab($0) }))
            if !state.guide.isEmpty, state.tab == .general || state.tab == .video {
                DYSearchChips(words: state.guide, selected: Binding(get: { state.chip }, set: { selectChip($0) }))
            }
        }
        .padding(.bottom, 4)
        switch state.tab {
        case .general:
            if let model = state.model {
                generalResults(model)
            }
        case .video:
            if let model = state.videos {
                DYSearchResults(model: model, onOpen: { i in openVideo(model, i) })
            }
        case .user:
            if let pager = state.users {
                DYSearchUserList(pager: pager) { u in onAuthor(DYSearchAuthorStub.aweme(u.author)) }
            }
        case .live:
            if let pager = state.lives {
                DYSearchLiveList(pager: pager) { room in
                    DYLiveModel.log("DDSEARCH open-live room=\(room.id)")
                    openLiveRoom?(room)
                }
            }
        }
    }

    /// 综合：用户卡在最上（同官方「用户」块），下面是视频网格
    @ViewBuilder private func generalResults(_ model: DYPagedModel) -> some View {
        VStack(spacing: 0) {
            if let u = state.generalUsers.first {
                Button { onAuthor(DYSearchAuthorStub.aweme(u.author)) } label: { DYSearchUserRow(user: u) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("douyin.search.general.user")
                Divider().opacity(0.3)
            }
            DYSearchResults(model: model, onOpen: { i in openVideo(model, i) })
        }
    }

    private func openVideo(_ model: DYPagedModel, _ i: Int) {
        state.presentsVideo = true
        open = DYListTarget(title: "搜索：\(state.keyword)", items: model.items, start: i, model: model)
    }

    /// 实际发给抖音的关键词：选了细分词就是「关键词 细分词」（官方点胶囊也是这样拼）
    private var effectiveKeyword: String {
        guard let c = state.chip, !c.isEmpty else { return state.lastRun }
        return state.lastRun + " " + c
    }

    private func selectTab(_ t: DYSearchTab) {
        guard t != state.tab else { return }
        state.tab = t
        DYLiveModel.log("DDSEARCH tab-select \(t)")
        prepareTab(t)
    }

    private func selectChip(_ c: String?) {
        guard c != state.chip else { return }
        state.chip = c
        // 细分词只影响综合 / 视频；用户、直播按原关键词
        state.videos = nil
        startGeneral(keepGuide: true)
        if state.tab == .video { prepareTab(.video) }
    }

    private func prepareTab(_ t: DYSearchTab) {
        let w = effectiveKeyword
        switch t {
        case .general: if state.model == nil { startGeneral(keepGuide: true) }
        case .video:
            if state.videos == nil {
                let m = DYPagedModel { [bridge] cur in try await bridge.search(w, offset: cur) }
                state.videos = m
                Task { await m.loadMore() }
            }
        case .user:
            if state.users == nil { let kw = state.lastRun; state.users = DYSearchPager { [bridge] cur in try await bridge.searchUsers(kw, offset: cur) } }
        case .live:
            if state.lives == nil { let kw = state.lastRun; state.lives = DYSearchPager { [bridge] cur in try await bridge.searchLive(kw, offset: cur) } }
        }
    }

    /// 综合第一页顺带拿用户卡和细分词；之后翻页只追加视频
    private func startGeneral(keepGuide: Bool) {
        let w = effectiveKeyword
        let session = state
        let m = DYPagedModel { [bridge] cur in
            let r = try await bridge.searchGeneral(w, offset: cur)
            if cur == "0" {
                await MainActor.run {
                    session.generalUsers = r.users
                    if !keepGuide || session.guide.isEmpty { session.guide = r.guide }
                }
            }
            return (r.items, r.cursor, r.hasMore)
        }
        state.model = m
        Task { await m.loadMore() }
    }

    private var hotSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("抖音热搜").font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary)
                .padding(.top, 20)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12, alignment: .leading)],
                      alignment: .leading, spacing: 6) {
                ForEach(state.hot) { item in
                    Button { run(item.word) } label: { DYHotSearchRow(item: item) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("douyin.search.hot.\(item.pos ?? 0)")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
    }

    /// 搜索框空着时，键盘「搜索」和右边「搜索」按钮都搜暗字（按当前视频猜的词）
    private func submit() {
        let typed = state.keyword.trimmingCharacters(in: .whitespaces)
        run(typed.isEmpty ? (state.hint ?? "") : typed)
    }

    private func run(_ word: String) {
        let w = word.trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty else { return }
        focused = false
        state.suggestions = []
        state.lastRun = w
        state.keyword = w
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_SEARCH_FIXTURE"] == "1" {
            let items = ProcessInfo.processInfo.environment["DOUDUO_PLAYBACK_FIXTURE"] == "1" || ProcessInfo.processInfo.environment["DOUDUO_GRID_FIXTURE"] == "1"
                ? Array(DYFeedModel.hashtagFixtures.dropFirst()) : []
            let model = DYPagedModel { _ in (items: items, cursor: "0", hasMore: false) }
            state.model = model
            Task { await model.loadMore() }
            return
        }
        #endif
        var h = history.filter { $0 != w }
        h.insert(w, at: 0)
        historyRaw = h.prefix(15).joined(separator: "\n")
        state.chip = nil
        state.guide = []
        state.generalUsers = []
        state.videos = nil
        state.users = nil
        state.lives = nil
        if !tabs.contains(state.tab) { state.tab = .general }
        startGeneral(keepGuide: false)
        if state.tab != .general { prepareTab(state.tab) }
    }
}

/// 用户结果转成作者页入口（作者页只用 author 字段）
enum DYSearchAuthorStub {
    static func aweme(_ a: DYAweme.Author) -> DYAweme {
        DYAweme(id: "search-user-" + (a.secUid ?? a.name), desc: "", width: 0, height: 0, duration: 0, play: nil,
                cover: nil, images: [], author: a, stats: .init(digg: 0, comment: 0, collect: 0, share: 0),
                music: "", userDigged: nil, isCollect: nil)
    }
}

private struct DYSearchResults: View {
    @ObservedObject var model: DYPagedModel
    let onOpen: (Int) -> Void
    var body: some View {
        DYGrid(items: model.items, hasMore: model.hasMore, loading: model.loading, error: model.error,
               onLoadMore: { Task { await model.loadMore() } }, onOpen: onOpen, loadOnlyOnUserScroll: true)
    }
}

/// 标签流式排版（搜索历史）
struct FlowTags: View {
    let tags: [String]
    let onTap: (String) -> Void
    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(tags, id: \.self) { t in
                Button { onTap(t) } label: {
                    Text(t).font(.subheadline).foregroundStyle(Color.primary)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Color.primary.opacity(0.12)))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 360
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(ProposedViewSize(width: min(s.sizeThatFits(.unspecified).width, w), height: nil))
            if x + sz.width > w, x > 0 { x = 0; y += row + spacing; row = 0 }
            x += sz.width + spacing; row = max(row, sz.height)
        }
        return CGSize(width: w, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(ProposedViewSize(width: min(s.sizeThatFits(.unspecified).width, bounds.width), height: nil))
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; row = max(row, sz.height)
        }
    }
}

// MARK: - 我的

struct DYMineScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appTheme) private var theme
    @Environment(\.dyMineVisible) private var mineVisible
    @AppStorage(DDChromeMode.key) private var chromeModeRaw = DDChromeMode.classic.rawValue
    let bridge: DouyinBridge
    let onLogin: () -> Void
    let onAuthor: (DYAweme) -> Void
    var onMessages: (() -> Void)? = nil
    /// 嵌在信息页里（跟信息共用右侧栏）：不画自己的返回键、不做左缘返回
    var embedded = false
    /// 内存缓存：「我的」被重建（切 Tab / 经典模式底栏切换）时直接用上次的资料和列表，先出画面再后台刷新。
    /// 换账号时清空（accountChanged）。
    @MainActor static var cachedUser: DYUser?
    @MainActor static var cachedModels: [DYListKind: DYPagedModel] = [:]
    @MainActor static var cachedKind: DYListKind = .post
    @State private var user: DYUser? = DYMineScreen.cachedUser
    @State private var userErr: String?
    @State private var kind: DYListKind = DYMineScreen.cachedKind
    @State private var models: [DYListKind: DYPagedModel] = DYMineScreen.cachedModels
    @State private var likeResyncTask: Task<Void, Never>?
    @State private var open: DYListTarget?
    @State private var relations: DYRelationsTarget?
    @State private var manageMsg: String?
    @State private var confirmClearHistory = false
    @State private var clearingHistory = false
    /// App 内登录页（DYAppLoginScreen）；检测到未登录时进「我的」先弹它
    @State private var showLogin = false
    @State private var showAccounts = false
    /// 发布作品：开抖音创作者中心的上传页（DYUploadScreen），关掉后刷新作品列表
    @State private var showUpload = false
    /// 批量管理（作品 / 喜欢 / 收藏）：多选后删除、改可见范围、取消喜欢 / 收藏、放进收藏夹
    @State private var managing = false
    @State private var picked: Set<String> = []
    @State private var batchBusy = false
    @State private var confirmBatch: DYMineBatch?
    @State private var moveTarget: [String]?
    /// 准备发到壁纸广场的自己的作品
    @State private var plazaPick: [DYAweme] = []
    @State private var plazaMine = false
    /// 「收藏」下的分类（网页版同款：收藏夹 / 视频 / 音乐 / 合集 / 短剧）
    @State private var collectSub: DYCollectSub = .video
    /// 这次打开期间已经自动弹过登录：放在静态里——简洁 / 极简模式在信息 ⇄ 我的之间切换会重建「我的」，
    /// @State 会被重置，导致每切回来一次就再弹一次登录
    private static var autoLoginShownAt: Date?
    private var autoLoginShown: Bool {
        get { Self.autoLoginShownAt.map { Date().timeIntervalSince($0) < 120 } ?? false }
        nonmutating set { Self.autoLoginShownAt = newValue ? Date() : nil }
    }

    var body: some View {
        NavigationStack {
            content
                // 左缘右滑返回（和左上「返回」同条件：经典模式下「我的」是底部 Tab，没有上一层）
                .dyEdgeBack(enabled: !embedded && !DDChromeMode.isClassic(chromeModeRaw)) { dismiss() }
                .modifier(DYSystemTabBar())
                .navigationTitle(user?.name ?? "我的")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(embedded ? .hidden : .automatic, for: .navigationBar)
                .toolbar {
                    if !embedded && !DDChromeMode.isClassic(chromeModeRaw) {
                        ToolbarItem(placement: .navigation) { Button("返回", systemImage: "chevron.backward") { dismiss() } }
                    }
                    // 嵌在信息页（简洁 / 极简）时「账号」在右侧栏，顶栏不放，免得跟返回键挤在一起
                    if !embedded {
                        ToolbarItem(placement: .primaryAction) {
                            Button("账号", systemImage: "person.2.circle") { showAccounts = true }
                                .accessibilityIdentifier("douyin.mine.accounts.toolbar")
                        }
                    }
                }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dyOpenAccounts)) { _ in if embedded { showAccounts = true } }
        .sheet(isPresented: $showAccounts) {
            DYAccountsScreen(onChanged: { Task { await accountChanged() } },
                             onAddAccount: {
                                 // 添加账号：先把当前账号存好并退出本机登录态，再弹登录页
                                 Task {
                                     await DYAccountStore.shared.signOut()
                                     await accountChanged(showLoginAfter: true)
                                 }
                             })
        }

    }

    /// 切换 / 退出 / 添加账号后：签名页重载，清空当前页面数据，重新读资料
    private func accountChanged(showLoginAfter: Bool = false) async {
        cancelLikeResync()
        DYLikeSyncCenter.shared.reset(reason: "accountChanged")
        user = nil; userErr = nil; models = [:]
        Self.cachedUser = nil; Self.cachedModels = [:]
        bridge.reload()
        onLogin()   // 外层刷新推荐流
        try? await Task.sleep(for: .seconds(2))
        await loadSelf()
        if showLoginAfter { try? await Task.sleep(for: .milliseconds(400)); showLogin = true }
    }

    private func loadSelf() async {
        #if DEBUG
        // UI 测试：假的已登录资料，用来检查「我的」页头布局（不读真账号）
        if ProcessInfo.processInfo.environment["DOUDUO_SELF_FIXTURE"] == "1" {
            user = DYUser(name: "测试账号", avatar: nil, signature: "这是一段测试用的个人简介，用来检查页头布局。",
                          secUid: "fixture", uid: "1", followers: 1280, following: 96, likes: 35600, works: 42,
                          ip: "IP属地：广东", cover: nil)
            userErr = nil
            if user != nil { models = [:]; ensure(kind) }
            return
        }
        #endif
        let previous = user
        do {
            let u = try await bridge.selfProfile()
            user = u; userErr = nil
            DYSessionWatch.shared.noteHealthy()
            Self.cachedUser = u
            // 作品 / 喜欢列表按 sec_uid 拉：以刚读到的当前账号为准
            bridge.selfSecCache = u.secUid
            await DYAccountStore.shared.remember(u)   // 登录过的账号存起来，之后可直接切换
        } catch {
            // 有缓存资料时网络抖一下不顶掉页面
            if user == nil { userErr = error.localizedDescription }
            DYLiveModel.log("DDMINE self err " + error.localizedDescription)
            // 有缓存资料时页面看着正常，登录可能已被作废：用私信接口再核对，确认了就弹登录
            if user != nil, DYCommentRecoveryScreen.saysLoggedOut(error) {
                await DYSessionWatch.shared.confirmRevoked(source: .profile, notify: false)
                if await DYSessionWatch.shared.currentIsRevoked(), DYSessionWatch.shared.claimPrompt() {
                    autoLoginShown = true
                    DYLiveModel.log("DDAPPLOGIN auto-show (session revoked)")
                    showLogin = true
                }
            }
        }
        // 同一账号再进来：列表沿用缓存（不清空、不重拉），只有换了账号才重建
        if let u = user, previous?.secUid != u.secUid {
            cancelLikeResync()
            // 首次读到资料（previous 为空）不算换号：此前在推荐流点的赞还等着同步，不能清
            if previous != nil { DYLikeSyncCenter.shared.reset(reason: "secUidChanged") }
            models = [:]; Self.cachedModels = [:]; ensure(kind)
        } else if user != nil, models.isEmpty {
            models = [:]; Self.cachedModels = [:]; ensure(kind)
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            if embedded {
                // 跟信息页「消息」标题同字号、同高度、同位置
                HStack {
                    Text("我的").font(.title2.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 20)
                .frame(height: theme.messages.headerHeight)
                .accessibilityIdentifier("douyin.mine.title")
            }
            header.padding(.horizontal, 16).padding(.bottom, 12)
            if user != nil {
                HStack(spacing: 10) {
                    Button { showUpload = true } label: {
                        Label("发布作品", systemImage: "plus.circle.fill").frame(maxWidth: .infinity)
                    }
                    .tint(.pink)
                    .accessibilityIdentifier("douyin.mine.upload")
                    Button { plazaMine = true } label: {
                        Label("我的广场作品", systemImage: "photo.stack").frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("douyin.mine.plaza")
                }
                .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                .buttonStyle(.bordered)
                .padding(.horizontal, 16).padding(.bottom, 10)
                .modifier(DYMinePlaza(pick: $plazaPick, managing: $plazaMine) { managing = false; picked = [] })
            }

            HStack(spacing: 22) {
                ForEach(DYListKind.allCases) { k in
                    Button { kind = k } label: {
                        VStack(spacing: 5) {
                            Text(k.title).font(.subheadline.weight(kind == k ? .bold : .medium))
                                .foregroundStyle(Color.primary.opacity(kind == k ? 1 : 0.6))
                            Capsule().fill(Color.primary).frame(width: 18, height: 2.5).opacity(kind == k ? 1 : 0)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("douyin.mine.\(k.rawValue)")
                }
            }
            .padding(.bottom, 6)

            if kind == .collect && !managing {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(DYCollectSub.allCases) { c in
                            Button { collectSub = c } label: {
                                Text(c.title).font(.caption.weight(collectSub == c ? .semibold : .regular))
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(Capsule().fill(Color.primary.opacity(collectSub == c ? 0.16 : 0.06)))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("douyin.mine.collect.\(c.rawValue)")
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.bottom, 6)
            }

            if (kind.supportsBatch && !(kind == .collect && collectSub != .video)) || kind == .history || manageMsg != nil {
                HStack(spacing: 10) {
                    if let manageMsg {
                        Text(manageMsg).font(.caption).foregroundStyle(.orange).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    if kind.supportsBatch && !(kind == .collect && collectSub != .video) {
                        if managing {
                            Text("已选 \(picked.count)").font(.caption).foregroundStyle(.secondary)
                            Button("全选") { picked = Set(models[kind]?.items.map(\.id) ?? []) }
                                .font(.caption).accessibilityIdentifier("douyin.mine.batch.all")
                            Button("完成") { managing = false; picked = [] }
                                .font(.caption.weight(.semibold)).accessibilityIdentifier("douyin.mine.batch.done")
                        } else {
                            Button("管理", systemImage: "checklist") { managing = true; picked = []; manageMsg = nil }
                                .font(.caption).accessibilityIdentifier("douyin.mine.batch")
                        }
                    }
                    if kind == .history {
                        Button(clearingHistory ? "清空中…" : "清空历史", systemImage: "trash") { confirmClearHistory = true }
                            .font(.caption)
                            .disabled(clearingHistory)
                            .accessibilityIdentifier("douyin.mine.history.clear")
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 6)
            }

            if kind == .collect && collectSub != .video {
                Group {
                    switch collectSub {
                    case .folders: DYCollectsFoldersScreen(bridge: bridge, onAuthor: onAuthor, embedded: true)
                    case .music: DYCollectedMusicScreen(bridge: bridge, embedded: true)
                    case .mix: DYCollectedMixesScreen(bridge: bridge, onAuthor: onAuthor, embedded: true)
                    case .series: DYCollectedMixesScreen(bridge: bridge, onAuthor: onAuthor, series: true, embedded: true)
                    case .video: EmptyView()
                    }
                }
                .id(collectSub)
                .scrollContentBackground(.hidden)
            } else if let m = models[kind] {
                DYMineList(model: m, showsPlayCount: kind.isWorks,
                           removeTitle: kind == .later ? "移出稍后再看" : nil,
                           onRemove: kind == .later ? { a in Task { await removeLater(a, from: m) } } : nil,
                           onRefresh: { await pullRefresh(m) },
                           selection: managing && kind.supportsBatch ? $picked : nil,
                           onPlaza: kind == .post ? { plazaPick = [$0] } : nil,
                           shared: kind == .post ? DTVForward.shared.sharedWorks : []) { i in
                    open = DYListTarget(title: kind.title, items: m.items, start: i, model: m)
                }
                .id(kind)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if managing && kind.supportsBatch { batchBar(m) }
                }
            }
        }
        .background(alignment: .top) {
            DYSelfProfileBackdrop(cover: user?.cover)
        }
        .background(Color.ddBackground.ignoresSafeArea())
        .task {
            #if DEBUG
            // UI-only entry fixture: a real public work, never a fake account list.
            if ProcessInfo.processInfo.environment["DOUDUO_COMMENT_ENTRY"] == "mine",
               let id = ProcessInfo.processInfo.environment["DOUDUO_VIDEO_ID"],
               let item = try? await bridge.awemeDetail(id) {
                open = DYListTarget(title: "评论布局回归", items: [item], start: 0, model: nil)
                return
            }
            #endif
            DYLiveModel.log("DDMINE appear cachedUser=\(user != nil) lists=\(models.count)")
            // 未登录：进「我的」先弹登录。看共享 cookie 有没有 sessionid，不等资料接口——
            // 真机上签名页没加载好时接口报的是「页面还没加载好 / 被拦截」，不是「未登录」，以前因此不弹
            #if DEBUG
            let selfFixture = ProcessInfo.processInfo.environment["DOUDUO_SELF_FIXTURE"] == "1"
            #else
            let selfFixture = false
            #endif
            if !selfFixture, !autoLoginShown {
                // 等待冷启动认证恢复栅栏完成（已有 cookie 时 <5ms 放行），避免快照尚未回写前误判未登录
                await DYSessionWatch.shared.waitUntilBootstrapped()
                if !(await DYLoginState.hasSession()) {
                    autoLoginShown = true
                    DYLiveModel.log("DDAPPLOGIN auto-show (no sessionid)")
                    showLogin = true
                }
            }
            await loadSelf()
            // cookie 还在但会话已失效（抖音侧退出 / 过期）：资料接口说未登录，也弹
            if user == nil, !autoLoginShown, userErr?.contains("未登录") == true {
                autoLoginShown = true
                DYLiveModel.log("DDAPPLOGIN auto-show (profile 未登录)")
                showLogin = true
            }
        }
        .sheet(isPresented: $showLogin, onDismiss: {
            // 网页登录组件把登录态写进共享 cookie：签名页重载后再读一次资料
            bridge.reload()
            Task { try? await Task.sleep(for: .seconds(2)); await loadSelf() }
            onLogin()
        }) {
            DYAppLoginScreen()
        }
        .onAppear {
            ensure(kind)
            reconcileLikesIfVisible()
        }
        .onDisappear { cancelLikeResync() }
        .onChange(of: mineVisible) { _, visible in
            if visible { reconcileLikesIfVisible() } else { cancelLikeResync() }
        }
        .onChange(of: kind) { _, k in
            manageMsg = nil; managing = false; picked = []; Self.cachedKind = k; ensure(k)
            reconcileLikesIfVisible()
        }
        .onReceive(DYLikeSyncCenter.shared.$lastChange) { _ in reconcileLikesIfVisible() }
        .onChange(of: open?.id) { _, opened in
            if opened == nil { reconcileLikesIfVisible() }
        }
        .confirmationDialog(confirmBatch?.title ?? "", isPresented: Binding(get: { confirmBatch != nil }, set: { if !$0 { confirmBatch = nil } }),
                            titleVisibility: .visible) {
            if let b = confirmBatch {
                Button(b.button, role: b.destructive ? .destructive : nil) { Task { await runBatch(b) } }
                    .accessibilityIdentifier("douyin.mine.batch.confirm")
            }
            Button("取消", role: .cancel) {}
        } message: { Text(confirmBatch?.message ?? "") }
        .sheet(item: Binding(get: { moveTarget.map { DYMoveRequest(ids: $0) } }, set: { moveTarget = $0?.ids })) { req in
            DYCollectsFolderPicker(bridge: bridge, ids: req.ids) { msg in
                manageMsg = msg; managing = false; picked = []
            }
        }

        .alert("清空观看历史？", isPresented: $confirmClearHistory) {
            Button("清空", role: .destructive) { Task { await clearHistory() } }
            Button("取消", role: .cancel) {}
        } message: { Text("清空后找不回来。") }
        .fullScreenCover(item: $open) { t in
            DYListPlayer(bridge: bridge, title: t.title, playback: t.playback,
                         loadMore: t.model.map { m in { await m.loadMore() } }, onAuthor: onAuthor, presentsAuthor: true)
        }
        .fullScreenCover(item: $relations) { t in
            DYRelationsScreen(bridge: bridge, kind: t.kind, uid: t.user.uid, secUid: t.user.secUid, manageFollowers: true)
        }
        .fullScreenCover(isPresented: $showUpload, onDismiss: {
            // 发完回来：作品数和「作品」栏重拉（抖音转码审核要一会儿，刚发的可能稍后才出现）
            Task {
                await refreshProfile()
                models[.post] = nil; Self.cachedModels[.post] = nil
                if kind == .post { ensure(.post) }
            }
        }) {
            DYUploadScreen()
        }
    }

    /// 下拉刷新：资料（粉丝 / 获赞 / 作品数）和当前这一栏一起重拉
    /// 其它栏的缓存作废，切过去时再拉新的。拉不到就保留原内容。
    private func pullRefresh(_ m: DYPagedModel) async {
        DYLiveModel.log("DDMINE pull-refresh kind=\(kind.rawValue)")
        if kind == .like { cancelLikeResync() }
        async let profile: Void = refreshProfile()
        await m.refresh(explicit: true)
        await profile
        let current = kind
        for k in models.keys where k != current { models[k] = nil }
        Self.cachedModels = models
    }

    private func cancelLikeResync() {
        likeResyncTask?.cancel()
        likeResyncTask = nil
    }

    private func applyLikeProjection() {
        guard let m = models[.like], m.hasLoadedFirstPage else { return }
        let projected = DYLikeSyncCenter.shared.project(items: m.items)
        let sameIDs = m.items.count == projected.count && zip(m.items, projected).allSatisfy {
            $0.id == $1.id && $0.userDigged == $1.userDigged
        }
        if !sameIDs { m.items = projected }
    }

    private func reconcileLikesIfVisible() {
        guard let m = models[.like] else { return }
        applyLikeProjection()
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_GRID_FIXTURE"] == "1" { return }
        #endif
        guard mineVisible, kind == .like, open == nil, m.hasLoadedFirstPage, !m.loading else { return }
        let sync = DYLikeSyncCenter.shared
        let stale = sync.lastSyncedAt.map { Date().timeIntervalSince($0) > 15 } ?? true
        guard sync.state.needsLikePageSync || sync.hasPendingAdds || stale else { return }
        startLikesPageSync(m, delayFirst: false)
    }

    private func startLikesPageSync(_ m: DYPagedModel, delayFirst: Bool) {
        cancelLikeResync()
        likeResyncTask = Task {
            if delayFirst {
                try? await Task.sleep(for: .seconds(2.5))
            } else {
                await m.refresh(explicit: false)
                guard !Task.isCancelled, mineVisible, kind == .like, open == nil, DYLikeSyncCenter.shared.hasPendingAdds else { return }
                try? await Task.sleep(for: .seconds(2.5))
            }
            guard !Task.isCancelled, mineVisible, kind == .like, open == nil,
                  DYLikeSyncCenter.shared.hasPendingAdds, !m.loading else { return }
            await m.refresh(explicit: false)
        }
    }

    private func refreshProfile() async {
        if let u = try? await bridge.selfProfile() {
            user = u; userErr = nil
            DYSessionWatch.shared.noteHealthy()
            Self.cachedUser = u
        }
    }

    /// 移出稍后再看。抖音确认了才从列表里拿掉。
    private func removeLater(_ a: DYAweme, from m: DYPagedModel) async {
        do {
            switch try await bridge.removeWatchLater(a.id) {
            case .ok: m.items.removeAll { $0.id == a.id }; manageMsg = nil
            case .notLoggedIn: manageMsg = "抖音未登录"
            case .failed(let why): manageMsg = "没移出去：" + why
            }
        } catch { manageMsg = "没移出去：" + error.localizedDescription }
    }

    /// 清空观看历史。成功后重新拉一遍，以抖音那边为准。
    private func clearHistory() async {
        guard !clearingHistory else { return }
        clearingHistory = true
        defer { clearingHistory = false }
        do {
            switch try await bridge.clearHistory() {
            case .ok:
                manageMsg = nil
                if let m = models[.history] { m.reset(); await m.loadMore() }
            case .notLoggedIn: manageMsg = "抖音未登录"
            case .failed(let why): manageMsg = "没清掉：" + why
            }
        } catch { manageMsg = "没清掉：" + error.localizedDescription }
    }

    /// 批量管理底栏：按当前栏给能做的操作
    private func batchBar(_ m: DYPagedModel) -> some View {
        let ids = m.items.filter { picked.contains($0.id) }.map(\.id)
        return HStack(spacing: 10) {
            switch kind {
            case .post, .secret:
                Menu {
                    ForEach([DYWorkAction.makePublic, .friendsOnly, .makePrivate], id: \.rawValue) { a in
                        Button(a.title) { confirmBatch = .works(a, ids) }
                    }
                } label: { Label("可见范围", systemImage: "eye") }
                    .accessibilityIdentifier("douyin.mine.batch.visibility")
                if kind == .post {
                    Button("壁纸广场", systemImage: "photo.stack") {
                        let open = m.items.filter { picked.contains($0.id) && $0.limited != true }
                        if open.count < ids.count {
                            DYActionHUD.show(open.isEmpty ? "未公开的作品不能发到壁纸广场" : "已跳过 \(ids.count - open.count) 个未公开的作品", icon: "lock.fill", duration: 2.5)
                        }
                        plazaPick = open
                    }
                        .accessibilityIdentifier("douyin.mine.batch.plaza")
                }
                Button("删除", systemImage: "trash", role: .destructive) { confirmBatch = .works(.delete, ids) }
                    .accessibilityIdentifier("douyin.mine.batch.delete")
            case .like:
                Button("取消喜欢", systemImage: "heart.slash", role: .destructive) { confirmBatch = .unlike(ids) }
                    .accessibilityIdentifier("douyin.mine.batch.unlike")
            case .collect:
                Button("放进收藏夹", systemImage: "folder.badge.plus") { moveTarget = ids }
                    .accessibilityIdentifier("douyin.mine.batch.move")
                Button("取消收藏", systemImage: "star.slash", role: .destructive) { confirmBatch = .uncollect(ids) }
                    .accessibilityIdentifier("douyin.mine.batch.uncollect")
            default: EmptyView()
            }
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered)
        .disabled(ids.isEmpty || batchBusy)
        .overlay { if batchBusy { ProgressView() } }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// 执行批量操作：抖音确认了才从列表里拿掉；部分失败的留着并说明
    private func runBatch(_ b: DYMineBatch) async {
        guard !batchBusy, let m = models[kind] else { return }
        batchBusy = true
        defer { batchBusy = false }
        let chosen = m.items.filter { b.ids.contains($0.id) }
        do {
            let r: DYBatchResult
            switch b {
            case .works(let a, let ids): r = try await bridge.manageMyWorks(ids, action: a)
            case .unlike: r = try await bridge.cancelLikes(chosen)
            case .uncollect: r = try await bridge.cancelCollects(chosen)
            }
            switch r.result {
            case .ok:
                let done = Set(b.ids).subtracting(r.failedIDs)
                if case .works(let a, _) = b, a != .delete {
                    for i in m.items.indices where done.contains(m.items[i].id) { m.items[i].limited = a != .makePublic }
                }
                if b.removesFromList { m.items.removeAll { done.contains($0.id) } }
                if case .unlike = b {
                    for id in done { DYLikeSyncCenter.shared.record(id: id, item: nil, liked: false) }
                }
                manageMsg = r.failedIDs.isEmpty ? "\(b.button)完成（\(done.count) 条）" : "\(done.count) 条成功，\(r.failedIDs.count) 条没处理掉"
                picked = Set(r.failedIDs)
                if r.failedIDs.isEmpty { managing = false }
                if case .works(let a, _) = b {
                    await refreshProfile()
                    // 改了可见范围：作品 ⇄ 私密作品 两栏都可能变，另一栏下次进来重拉
                    if a != .delete {
                        m.items.removeAll { done.contains($0.id) && ((kind == .secret) != (a == .makePrivate)) }
                        for other in [DYListKind.post, .secret] where other != kind { models[other] = nil; Self.cachedModels[other] = nil }
                    }
                }
            case .notLoggedIn: manageMsg = "抖音未登录"
            case .failed(let why): manageMsg = "\(b.button)失败：" + why
            }
        } catch { manageMsg = "\(b.button)失败：" + error.localizedDescription }
    }

    private func ensure(_ k: DYListKind) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_COMMENT_ENTRY"] == "mine" { return }
        if ProcessInfo.processInfo.environment["DOUDUO_GRID_FIXTURE"] == "1" {
            guard models[k] == nil else { return }
            // 夹具：每拉一次第一页记一笔，UI 测试据此确认下拉刷新真的重拉了
            let model = DYPagedModel { cur in
                DYLiveModel.log("DDMINE fixture fetch cursor=\(cur)")
                return (items: DYFeedModel.hashtagFixtures, cursor: "0", hasMore: false)
            }
            models[k] = model
            Task { await model.loadMore() }
            return
        }
        #endif
        guard models[k] == nil else { return }
        let reconcileLike: ((_ reqCursor: String, _ server: DYPagedModel.PagePayload, _ existing: DYPagedModel.PagePayload, _ explicit: Bool) -> DYPagedModel.PagePayload)? = k == .like ? { reqCursor, server, existing, explicit in
            if reqCursor == "0" {
                return DYLikeSyncCenter.shared.reconcileFirstPage(server: server, existing: existing, explicit: explicit)
            }
            return (DYLikeSyncCenter.shared.filterPageItems(server.items), server.cursor, server.hasMore)
        } : nil
        let m = DYPagedModel(fetch: { [bridge] cur in
            let r = try await bridge.myList(k, cursor: cur)
            // 诊断：「我的」作品封面不显示——看接口给没给封面地址、是什么样的地址
            let noCover = r.items.filter { ($0.cover ?? "").isEmpty }.count
            let sample = r.items.first?.cover ?? "-"
            DYLiveModel.log("DDMINE list=\(k.rawValue) n=\(r.items.count) noCover=\(noCover) sample=\(sample)")
            return r
        }, reconcile: reconcileLike)
        models[k] = m
        Self.cachedModels[k] = m
        Task {
            await m.loadMore()
            if k == .like, mineVisible, kind == .like, open == nil, DYLikeSyncCenter.shared.hasPendingAdds {
                startLikesPageSync(m, delayFirst: true)
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        if let u = user {
            DYUserHeader(user: u,
                         onFollowing: { relations = DYRelationsTarget(kind: .following, user: u) },
                         onFollowers: { relations = DYRelationsTarget(kind: .followers, user: u) },
                         onAccounts: { showAccounts = true })
        } else if let e = userErr {
            VStack(spacing: 10) {
                Text(e.contains("未登录") ? "还没登录抖音" : e).foregroundStyle(Color.primary.opacity(0.8)).font(.subheadline)
                Button("去登录") { showLogin = true }.buttonStyle(.borderedProminent).tint(.pink)
                    .accessibilityIdentifier("douyin.mine.login")
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
        } else {
            ProgressView().tint(.primary).frame(height: 80)
        }
    }
}

private struct DYMineList: View {
    @ObservedObject var model: DYPagedModel
    var showsPlayCount = false
    var removeTitle: String? = nil
    var onRemove: ((DYAweme) -> Void)? = nil
    var onRefresh: (() async -> Void)? = nil
    var selection: Binding<Set<String>>? = nil
    var onPlaza: ((DYAweme) -> Void)? = nil
    var shared: Set<String> = []
    let onOpen: (Int) -> Void
    var body: some View {
        DYGrid(items: model.items, hasMore: model.hasMore, loading: model.loading, error: model.error,
               onLoadMore: { Task { await model.loadMore() } }, onOpen: onOpen, showsPlayCount: showsPlayCount,
               removeTitle: removeTitle, onRemove: onRemove, onRefresh: onRefresh, selection: selection,
               onPlaza: onPlaza, shared: shared)
    }
}

/// 「我的」页顶部封面。没有 URL、URL 无效或图片失败时不画这层，页面仍是原来的黑底。
private struct DYSelfProfileBackdrop: View {
    let cover: String?
    @Environment(\.dyTrailingColumnClaimed) private var trailingClaimed

    private var url: URL? {
        guard let cover, !cover.isEmpty, let url = URL(string: cover),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return url
    }

    var body: some View {
        if let url {
            // 宽度写死为容器宽度：以前 scaledToFill 后接 .frame(maxWidth: .infinity)，
            // 封面比例比容器宽时这个框会按图片自身宽度撑开（居中），clipped 只裁到撑开后的框，
            // 右边就画出容器、盖到右侧栏那一列（合屏时最明显）。顶部仍延伸到状态栏。
            GeometryReader { geo in
                let inset = geo.safeAreaInsets
                // 概念模式信息页把右侧系统竖栏那一列也给了内容区：那时右侧安全区是有意占用的，不能再扣，
                // 否则封面只铺到原来的位置，跟下面的内容错开一截
                let width = max(0, geo.size.width - inset.leading - (trailingClaimed ? 0 : inset.trailing))
                CachedAsyncImage(url: url, thumbnailMaxPixel: 1600) { image in
                    image.resizable().scaledToFill()
                        .frame(width: width, height: 240)
                        .clipped()
                        .overlay {
                            LinearGradient(
                                colors: [.ddBackground.opacity(0.88), .ddBackground.opacity(0.72), .ddBackground],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        }
                } placeholder: {
                    Color.clear
                }
                .frame(width: width, height: 240)
                .padding(.leading, inset.leading)
            }
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

struct DYUserHeader: View {
    let user: DYUser
    /// 「关注 / 粉丝」数字可点（传了回调才显示为按钮）；不传保持纯展示，作者页不受影响
    var onFollowing: (() -> Void)? = nil
    var onFollowers: (() -> Void)? = nil
    /// 自己的主页：名字旁加倒三角，点开账号管理（同官方 App）
    var onAccounts: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                CachedAsyncImage(url: user.avatar.flatMap(URL.init(string:))) { img in img.resizable().scaledToFill() }
                    placeholder: { Color.primary.opacity(0.1) }
                    .frame(width: 72, height: 72).clipShape(Circle())
                VStack(alignment: .leading, spacing: 4) {
                    if let onAccounts {
                        Button(action: onAccounts) {
                            HStack(spacing: 8) {
                                Text(user.name).font(.title3.weight(.bold)).foregroundStyle(Color.primary)
                                Image(systemName: "arrowtriangle.down.fill")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(Color.primary.opacity(0.7))
                                    .frame(width: 20, height: 20)
                                    .background(Color.primary.opacity(0.1), in: Circle())
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(user.name)，切换账号")
                        .accessibilityIdentifier("douyin.mine.accounts")
                    } else {
                        Text(user.name).font(.title3.weight(.bold)).foregroundStyle(Color.primary)
                    }
                    if let ip = user.ip, !ip.isEmpty {
                        Text(ip).font(.caption).foregroundStyle(Color.primary.opacity(0.55))
                    }
                }
            }
            HStack(spacing: 20) {
                stat(user.likes, "获赞")
                statTap(user.following, "关注", onFollowing, "douyin.header.following")
                statTap(user.followers, "粉丝", onFollowers, "douyin.header.followers")
                stat(user.works, "作品")
            }
            if !user.signature.isEmpty {
                Text(user.signature).font(.footnote).foregroundStyle(Color.primary.opacity(0.75)).lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private func stat(_ n: Int, _ t: String) -> some View {
        HStack(spacing: 4) {
            Text(DYFormat.count(n)).font(.subheadline.weight(.bold)).foregroundStyle(Color.primary)
            Text(t).font(.caption).foregroundStyle(Color.primary.opacity(0.6))
        }
    }
    @ViewBuilder
    private func statTap(_ n: Int, _ t: String, _ act: (() -> Void)?, _ id: String) -> some View {
        if let act {
            Button(action: act) {
                stat(n, t).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(id)
        } else {
            // Read-only author statistics use the same colors as interactive
            // account statistics; a disabled Button would dim only these two.
            stat(n, t).accessibilityIdentifier(id)
        }
    }
}

// MARK: - 作者主页（资料卡 + 原生作品网格；网页版只作兜底）

struct DYAuthorScreen: View {
    let bridge: DouyinBridge
    let author: DYAweme.Author
    let onWeb: (URL) -> Void
    var onClose: (() -> Void)? = nil
    var onWorkPresentationChange: ((Bool) -> Void)? = nil
    /// 刚刚看过的作品 ID；不传就取打开主页那一刻正在播的视频（只有它确实是这个作者的作品才会标出来）
    var focusAwemeID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var recentID: String?
    @State private var user: DYUser?
    @State private var err: String?
    @State private var posts: [DYAweme] = []
    @State private var cursor = "0"
    @State private var hasMore = true
    @State private var loading = false
    @State private var postErr: String?
    @State private var followed = false
    @State private var followUID: String?
    @State private var followBusy = false
    @State private var followMsg: String?
    @State private var blocked = false
    /// 我自己的 sec_uid；没认出我是谁之前不给拉黑入口
    @State private var selfSec: String?
    @State private var blockBusy = false
    @State private var confirmBlock = false
    @State private var player: DYAuthorPlay?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let u = user {
                DYUserHeader(user: u)
            } else if let err {
                Text(err).foregroundStyle(Color.primary.opacity(0.7)).font(.footnote)
            } else {
                ProgressView().tint(.primary).frame(maxWidth: .infinity, minHeight: 72)
            }
            if let s = author.secUid, let u = URL(string: "https://www.douyin.com/user/\(s)") {
                Button {
                    close()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { onWeb(u) }
                } label: {
                    Text("网页版")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.primary.opacity(0.7))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.author.web")
            }
            if let followMsg {
                Text(followMsg).font(.caption2).foregroundStyle(.orange)
            }
            DYGrid(items: posts, hasMore: hasMore, loading: loading, error: postErr, onLoadMore: { requestMore() }, onOpen: { i in
                onWorkPresentationChange?(true)
                player = DYAuthorPlay(playback: DYListPlayback(items: posts, start: i))
            }, focusID: recentID)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("douyin.author.works")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .background(Color.ddBackground)
        .dyEdgeBack(enabled: edgeBackEnabled) { close() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.author.panel")
        .navigationBarBackButtonHidden()
        .toolbar(.hidden, for: .tabBar)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("返回", systemImage: "chevron.backward", action: close)
                    .accessibilityIdentifier("douyin.author.back")
            }
            .dyVerticalPreferred()
            ToolbarItem(placement: .primaryAction) { followButton }
                .dyVerticalPreferred()
            if canBlock {
                ToolbarItem(placement: .primaryAction) { blockMenu }
                    .dyVerticalPreferred()
            }
        }
        .alert(blocked ? "解除拉黑？" : "拉黑这个人？", isPresented: $confirmBlock) {
            Button(blocked ? "解除拉黑" : "拉黑", role: blocked ? nil : .destructive) { Task { await toggleBlock() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text(blocked ? "解除拉黑后，对方可以搜索到你，可以给你发私信" : "拉黑后，对方将无法搜索到你，也不能给你发私信")
        }
        .fullScreenCover(item: $player, onDismiss: {
            onWorkPresentationChange?(false)
            // 从主页点开作品看完回来：「刚刚看过」换成最后停留的那条
            let last = DDNowPlaying.id
            if !last.isEmpty, posts.contains(where: { $0.id == last }) { recentID = last }
        }) { p in
            DYListPlayer(bridge: bridge, title: author.name.isEmpty ? "作品" : author.name, playback: p.playback,
                         loadMore: { await loadPosts() }, onAuthor: { _ in })
        }
        .task {
            guard let s = author.secUid else { err = "没有作者信息"; hasMore = false; return }
            async let profile: Void = loadProfile(s)
            async let state: Void = loadFollow(s)
            _ = await (profile, state)
            #if DEBUG
            // Exercise the real author -> work navigation when a logged-out
            // posts request returns an empty list. Only a matching public work
            // is seeded; the release build never includes this test route.
            if ProcessInfo.processInfo.environment["DOUDUO_AUTHOR_WORK_FIXTURE"] == "1",
               let id = ProcessInfo.processInfo.environment["DOUDUO_VIDEO_ID"],
               let item = try? await bridge.awemeDetail(id), item.author.secUid == s {
                posts = [item]
                hasMore = false
                return
            }
            #endif
            _ = await loadPosts()
            await locateRecent(s)
        }
    }

    /// 同抖音：刚刚看过的作品不在第一页时继续往下翻，直到翻到它（先核实它确实是这个作者的，别白翻）
    private func locateRecent(_ sec: String) async {
        let candidate = focusAwemeID ?? (DDNowPlaying.id.isEmpty ? nil : DDNowPlaying.id)
        guard let id = candidate, !id.isEmpty else { return }
        if posts.contains(where: { $0.id == id }) { recentID = id; DYLiveModel.log("DDAUTHOR recent found page=1 id=\(id)"); return }
        guard hasMore, let item = try? await bridge.awemeDetail(id), item.author.secUid == sec else { return }
        for page in 2...30 {
            guard hasMore, !Task.isCancelled else { break }
            while loading { try? await Task.sleep(for: .milliseconds(120)) }
            _ = await loadPosts()
            if posts.contains(where: { $0.id == id }) {
                recentID = id
                DYLiveModel.log("DDAUTHOR recent found page=\(page) id=\(id)")
                return
            }
        }
        DYLiveModel.log("DDAUTHOR recent not found id=\(id) n=\(posts.count)")
    }

    private func close() { if let onClose { onClose() } else { dismiss() } }
    /// 经典模式右半屏博主窗格（onClose 由宿主给）左缘是分界线，不挂边缘返回
    private var edgeBackEnabled: Bool { onClose == nil }

    /// 自己的主页不给拉黑入口；没登录（认不出我是谁）时也不给
    private var canBlock: Bool {
        guard let sec = author.secUid, !sec.isEmpty, let me = selfSec, !me.isEmpty else { return false }
        return sec != me
    }

    private var blockMenu: some View {
        Menu {
            Button(blocked ? "解除拉黑" : "拉黑", systemImage: blocked ? "hand.raised.slash" : "hand.raised") { confirmBlock = true }
                .disabled(blockBusy)
                .accessibilityIdentifier("douyin.author.block")
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("更多")
        .accessibilityIdentifier("douyin.author.more")
    }

    private func toggleBlock() async {
        guard !blockBusy else { return }
        guard let sec = author.secUid, !sec.isEmpty, let uid = followUID ?? author.uid, !uid.isEmpty else {
            followMsg = "还没拿到对方的账号信息，稍后再试"
            return
        }
        blockBusy = true
        defer { blockBusy = false }
        let want = !blocked
        do {
            switch try await bridge.blockUser(uid: uid, secUid: sec, block: want) {
            case .ok:
                // 关注关系以抖音那边为准重读一遍；拉黑状态用这次写入的回执（回执里的 block_status 已核对过）
                await loadFollow(sec)
                blocked = want
                followMsg = want ? "已拉黑" : "已解除拉黑"
            case .notLoggedIn:
                followMsg = "抖音未登录"
            case .failed(let why):
                followMsg = (want ? "没拉黑：" : "没解除：") + why
            }
        } catch {
            followMsg = (want ? "没拉黑：" : "没解除：") + error.localizedDescription
        }
    }

    @ViewBuilder
    private var followButton: some View {
        let uid = followUID ?? author.uid
        Button(followBusy ? "处理中" : (followed ? "已关注" : "关注"),
               systemImage: followed ? "person.badge.minus" : "person.badge.plus") {
            Task { await toggleFollow() }
        }
        .disabled(followBusy || uid == nil || uid?.isEmpty == true)
        .accessibilityIdentifier("douyin.author.follow")
    }

    private func loadProfile(_ sec: String) async {
        do { user = try await bridge.userProfile(sec) } catch { err = error.localizedDescription }
    }

    private func loadFollow(_ sec: String) async {
        if let s = try? await bridge.followState(sec: sec) {
            followed = s.followed
            blocked = s.blocked
            if selfSec == nil { selfSec = try? await bridge.selfSecUid() }
            bridge.rememberFollow(author, followed: s.followed)
            if let uid = s.uid, !uid.isEmpty { followUID = uid }
        }
    }

    private func requestMore() {
        guard !loading, hasMore, author.secUid != nil else { return }
        loading = true
        Task { _ = await loadPosts(alreadyLocked: true) }
    }

    private func loadPosts(alreadyLocked: Bool = false) async -> [DYAweme] {
        guard hasMore, let sec = author.secUid else { return [] }
        if !alreadyLocked {
            guard !loading else { return [] }
            loading = true
        }
        defer { loading = false }
        do {
            let r = try await bridge.userPosts(sec, cursor: cursor)
            let seen = Set(posts.map(\.id))
            let fresh = r.items.filter { !seen.contains($0.id) }
            posts.append(contentsOf: fresh)
            hasMore = r.hasMore && !r.items.isEmpty && r.cursor != cursor
            cursor = r.cursor
            postErr = nil
            DYLiveModel.log("DDPOST sec=\(sec.prefix(8)) n=\(fresh.count) more=\(hasMore)")
            return fresh
        } catch {
            postErr = error.localizedDescription
            hasMore = false
            DYLiveModel.log("DDPOST error \(error.localizedDescription)")
            return []
        }
    }

    /// 只在按钮点击时发关注。不要在测试里点。
    private func toggleFollow() async {
        guard let uid = followUID ?? author.uid, !uid.isEmpty, !followBusy else { return }
        followBusy = true
        defer { followBusy = false }
        let want = !followed
        do {
            switch try await bridge.followUser(uid, follow: want) {
            case .ok:
                followed = want
                bridge.rememberFollow(author, followed: want)
                followMsg = nil
            case .notLoggedIn:
                followMsg = "抖音未登录"
            case .failed(let why):
                followMsg = why
            }
        } catch {
            followMsg = error.localizedDescription
        }
    }
}

private struct DYAuthorPlay: Identifiable {
    let id = UUID()
    let playback: DYListPlayback
}

// MARK: - 关注流

extension Notification.Name {
    /// 已在关注页时再次点顶部「关注」：不新增刷新按钮，直接重拉第一页。
    static let dyRefreshFollowFeed = Notification.Name("dyRefreshFollowFeed")
}

struct DYFollowFeed: View {
    @ObservedObject var bridge: DouyinBridge
    let insets: EdgeInsets
    let active: Bool
    /// 跟推荐流共用预热池：从推荐切到关注时，后面 5 条已经建好，不用重新预热。
    var sharedPreloader: DYPreloader? = nil
    let onAuthor: (DYAweme) -> Void
    let onLogin: () -> Void
    let onToast: (String) -> Void
    let onComments: (DYAweme) -> Void
    var onShowRecommendations: (() -> Void)? = nil
    /// 经典模式把列表模型留在不会随频道切换销毁的屏幕上，避免每次进入都重新请求。
    var retainedList: DYPagedModelHolder? = nil
    /// 经典模式把当前作品 ID 留在屏幕上。视图被拆掉后再进来，按这个 ID 恢复，而不是第一条。
    var preservedSelection: Binding<String?>? = nil
    var onChannelDrag: ((CGFloat, CGFloat) -> Void)? = nil
    var onChannelDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @StateObject private var ownedList = DYPagedModelHolder()
    private var list: DYPagedModelHolder { retainedList ?? ownedList }
    @State private var ownedID: String?
    private var currentID: Binding<String?> { preservedSelection ?? $ownedID }
    /// 同上：滚动位置与「当前条」分开，停住才切当前条
    @State private var scrollPos: String?
    @State private var ownedPreloader = DYPreloader()
    private var preloader: DYPreloader { sharedPreloader ?? ownedPreloader }
    @State private var resume: [String: Double] = [:]
    @State private var likedState: [String: Bool] = [:]
    @State private var collected: Set<String> = []

    private func isLiked(_ item: DYAweme) -> Bool {
        if let local = likedState[item.id] { return local }
        if let synced = DYLikeSyncCenter.shared.overrides[item.id] { return synced }
        return item.userDigged == 1
    }

    var body: some View {
        let m = list.model(bridge)
        ZStack {
            if m.items.isEmpty {
                VStack(spacing: 12) {
                    if let e = m.error {
                        Text(e).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        HStack {
                            Button("重试") {
                                m.reset(); currentID.wrappedValue = nil
                                Task {
                                    await m.loadMore()
                                    currentID.wrappedValue = DYFollowFeedSelection.restored(preserved: nil, ids: m.items.map(\.id))
                                }
                            }
                                .buttonStyle(.borderedProminent)
                            Button("登录") { onLogin() }.buttonStyle(.bordered)
                        }
                    } else if m.loading || m.hasMore {
                        ProgressView().tint(.primary)
                        Text("加载关注…").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("关注的人还没有新作品").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    DYPagerStack(items: m.items, currentID: currentID.wrappedValue, page: { item in
                            DYVideoPage(item: item, isCurrent: active && item.id == currentID.wrappedValue, insets: insets,
                                        resume: resume[item.id], liked: isLiked(item),
                                        collected: collected.contains(item.id) || item.isCollect == 1,
                                        onLike: { like(item.id, force: nil) }, onCollect: { collect(item.id) },
                                        onDoubleTap: { like(item.id, force: true) }, onComments: { onComments(item) },
                                        onAuthor: { onAuthor(item) }, onSavePosition: { resume[item.id] = $0 },
                                        preloader: preloader, bridge: bridge, onToast: onToast,
                                        onNavigateLeft: onChannelDrag == nil ? onShowRecommendations : nil,
                                        onChannelDrag: onChannelDrag, onChannelDragEnd: onChannelDragEnd)
                    })
                    .scrollTargetLayout()
                    .background(DYPagingSpeedBridge(ids: m.items.map(\.id), currentID: currentID))
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $scrollPos, anchor: .center)
                .onAppear { scrollPos = currentID.wrappedValue }
                .onChange(of: currentID.wrappedValue) { _, new in if scrollPos != new { scrollPos = new } }
                // 兜底：分页代理偶尔没回调 didSettle，滚动已经停在新一页但 currentID 还是旧的，
                // 那一页就永远 active=false（黑屏、拖进度条不播）。以 scrollPos 为准补一次。
                .onChange(of: scrollPos) { _, new in
                    guard let new, m.items.contains(where: { $0.id == new }),
                          currentID.wrappedValue != new else { return }
                    currentID.wrappedValue = new
                }
                .scrollIndicators(.hidden)
                .ignoresSafeArea()
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.follow.feed")
        .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { value in
            guard m.items.isEmpty, let onChannelDrag,
                  abs(value.translation.width) > abs(value.translation.height) * 1.2 else { return }
            onChannelDrag(value.translation.width, 0)
        }.onEnded { value in
            if let onChannelDragEnd, m.items.isEmpty {
                let horizontal = abs(value.translation.width) > abs(value.translation.height) * 1.2
                if horizontal {
                    onChannelDragEnd(value.translation.width, value.predictedEndTranslation.width, 0, false)
                } else {
                    onChannelDragEnd(0, 0, 0, true)
                }
                return
            }
            guard m.items.isEmpty, value.translation.width < -60,
                  abs(value.translation.width) > abs(value.translation.height) * 1.2 else { return }
            onShowRecommendations?()
        })
        .task {
            // 进关注页先收掉可能残留的沉浸/清屏状态，保证顶部页签和右侧按钮都在。
            DYImmersiveState.shared.on = false
            #if DEBUG
            // Exercise the real following player without requiring an account.
            if ProcessInfo.processInfo.environment["DOUDUO_COMMENT_ENTRY"] == "follow",
               let id = ProcessInfo.processInfo.environment["DOUDUO_VIDEO_ID"],
               let item = try? await bridge.awemeDetail(id) {
                m.items = [item]; m.hasMore = false; currentID.wrappedValue = item.id
                return
            }
            #endif
            if m.items.isEmpty { await m.loadMore() }
            // 进关注就把第二页也拉回来：原来要划到第 5 条才补，前几条滑动时常常还没下一条可播。
            if m.hasMore { Task { await m.loadMore() } }
            let restored = DYFollowFeedSelection.restored(preserved: currentID.wrappedValue, ids: m.items.map(\.id))
            if currentID.wrappedValue != restored { currentID.wrappedValue = restored }
        }
        .onChange(of: currentID.wrappedValue) { old, new in
            if new == nil, let old, m.items.contains(where: { $0.id == old }) { currentID.wrappedValue = old; return }
            guard let i = m.items.firstIndex(where: { $0.id == new }) else { return }
            preloader.update(m.items, current: i)
            // 跟推荐流一样更新本地缓存的聚焦：后面几条按设置整条/开头预下，
            // 关注流以前漏了这一步，划到下一条只能现下，所以比推荐流卡。
            let current = m.items[i]
            let ahead = Array(m.items.dropFirst(i + 1))
            Task {
                await DYVideoCache.shared.markWatched(current.id)
                await DYVideoCache.shared.focus(current: current, ahead: ahead)
            }
            // 当前条没有可播地址（接口偶尔只给封面）：补拉详情换上新地址，否则这条永远转圈。
            if current.play == nil, current.images.isEmpty {
                Task {
                    guard let fresh = try? await bridge.awemeDetail(current.id), fresh.play != nil,
                          let j = m.items.firstIndex(where: { $0.id == current.id }) else { return }
                    m.items[j] = fresh
                }
            }
            // 跟推荐流同一阈值：后面不足 6 条就补，快划时不会等到只剩 4 条才拉。
            if i >= m.items.count - 6 { Task { await m.loadMore() } }
        }
        // 再次点顶部「关注」= 手动刷新；不需要额外按钮。
        .onReceive(NotificationCenter.default.publisher(for: .dyRefreshFollowFeed)) { _ in
            Task { await refreshFollow() }
        }
        // 用户在看得见但不是当前条的页面上拖了进度条：把它切成当前条，松手才会真的播。
        .onReceive(NotificationCenter.default.publisher(for: .dyRequestActivateVideo)) { note in
            guard let id = note.object as? String, m.items.contains(where: { $0.id == id }),
                  currentID.wrappedValue != id else { return }
            currentID.wrappedValue = id
        }
        // 关注页只放关注作品。关注主播开播统一走直播页的「我的关注」。
        .onChange(of: active) { _, a in if !a, sharedPreloader == nil { ownedPreloader.clear() } }
        .onReceive(DYLikeSyncCenter.shared.$lastChange) { change in
            if let change {
                likedState[change.id] = change.liked
                if let i = m.items.firstIndex(where: { $0.id == change.id }) {
                    m.items[i].userDigged = change.liked ? 1 : 0
                }
            } else {
                likedState.removeAll()
            }
        }
        .onDisappear { if sharedPreloader == nil { ownedPreloader.clear() } }
    }

    /// 重拉关注第一页：旧列表先留着，拉到了再替换；失败的提示由模型自己留存。
    private func refreshFollow() async {
        let m = list.model(bridge)
        guard !m.loading else { return }
        onToast("正在刷新关注…")
        await m.refresh(explicit: true)
        guard !Task.isCancelled, !m.items.isEmpty else { return }
        if let id = currentID.wrappedValue, m.items.contains(where: { $0.id == id }) {
            // 还在列表里就停在原视频，不打断播放
        } else {
            currentID.wrappedValue = m.items.first?.id
        }
        onToast("关注已刷新")
    }

    private func like(_ id: String, force: Bool?) {
        let m = list.model(bridge)
        let index = m.items.firstIndex(where: { $0.id == id })
        let item = index.map { m.items[$0] }
        let has = item.map(isLiked) ?? (likedState[id] ?? DYLikeSyncCenter.shared.overrides[id] ?? false)
        let want = force ?? !has
        guard want != has else { return }
        let previousLocal = likedState[id]
        let previousDigged = item?.userDigged
        likedState[id] = want
        if let index { m.items[index].userDigged = want ? 1 : 0 }
        func revert() {
            likedState[id] = previousLocal
            if let i = m.items.firstIndex(where: { $0.id == id }) { m.items[i].userDigged = previousDigged }
        }
        Task {
            do {
                switch try await bridge.digg(id, like: want, itemType: item?.diggItemType ?? 0) {
                case .ok:
                    let latest = m.items.first(where: { $0.id == id }) ?? item
                    DYLikeSyncCenter.shared.record(id: id, item: latest, liked: want)
                case .notLoggedIn:
                    revert()
                    onToast("抖音未登录：菜单 → 网页版 / 登录")
                case .failed(let why):
                    revert()
                    onToast("点赞失败：\(why)")
                }
            } catch {
                revert()
                onToast("点赞失败：\(error.localizedDescription)")
            }
        }
    }

    private func collect(_ id: String) {
        let want = !collected.contains(id)
        if want { collected.insert(id) } else { collected.remove(id) }
        Task {
            let r = try? await bridge.favorite(id, add: want)
            if case .ok = r {
                if want { DYCollectPrompt.shared.show(id, owner: .feed) } else { onToast("已取消收藏") }
                return
            }
            if want { collected.remove(id) } else { collected.insert(id) }
            onToast("收藏失败")
        }
    }
}

/// DYPagedModel 需要 bridge 才能建，StateObject 包一层延迟创建
@MainActor
final class DYPagedModelHolder: ObservableObject {
    private var m: DYPagedModel?
    private var sub: Any?
    func model(_ b: DouyinBridge) -> DYPagedModel {
        if let m { return m }
        let n = DYPagedModel { cur in try await b.followFeed(cursor: cur) }
        sub = n.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        m = n
        return n
    }

    func resetModel() {
        sub = nil
        m = nil
        objectWillChange.send()
    }
}

extension ToolbarContent {
    @ToolbarContentBuilder func dyVerticalPreferred() -> some ToolbarContent {
        if #available(iOS 27.1, *) { self.axisBehavior(.verticalPreferred) }
        else { self }
    }
}

#if DEBUG
private struct DYSelfProfileBackdropPreview: View {
    let cover: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DYUserHeader(user: DYUser(
                name: "预览", avatar: nil, signature: "封面预览",
                secUid: "preview", uid: "0", followers: 12, following: 3,
                likes: 40, works: 5, ip: nil, cover: cover))
                .padding(16)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(alignment: .top) { DYSelfProfileBackdrop(cover: cover) }
        .background(Color.ddBackground)
    }
}

#Preview("无封面") {
    DYSelfProfileBackdropPreview(cover: nil)

}

#Preview("无效地址") {
    DYSelfProfileBackdropPreview(cover: "not a url")

}
#endif

extension EnvironmentValues {
    /// 外层已经把右侧安全区（系统竖栏那一列）划给内容区用：子视图别再按 safeAreaInsets.trailing 往回缩
    @Entry var dyTrailingColumnClaimed = false
}
