// 原生私信：直连抖音网页 IM 后端 imapi.douyin.com（protobuf over HTTPS，只用登录 cookie 鉴权，不需要请求签名）。
// 信封与命令号参照 xianyulolo8/douyin-spark（MIT）的 douyin_im.py / spark.py；字段号经本机只读实测核对。
// 只做：拉会话列表、读某会话最近消息、发文字消息。发送结果严格核对回执，拿不准时报「未确认」，绝不自动重发。
import Foundation
import UIKit
import WebKit

// MARK: - 无 schema 的 protobuf 编解码

enum DYPB {
    typealias Fields = [Int: [Value]]
    enum Value {
        case int(UInt64)
        case bytes(Data)
        var int: UInt64? { if case .int(let v) = self { return v }; return nil }
        var data: Data? { if case .bytes(let d) = self { return d }; return nil }
        var string: String? { data.flatMap { String(data: $0, encoding: .utf8) } }
    }

    static func varint(_ v: UInt64) -> Data {
        var v = v, out = Data()
        repeat {
            var b = UInt8(v & 0x7f); v >>= 7
            if v != 0 { b |= 0x80 }
            out.append(b)
        } while v != 0
        return out
    }
    static func field(_ n: Int, _ v: UInt64) -> Data { varint(UInt64(n << 3)) + varint(v) }
    static func field(_ n: Int, _ d: Data) -> Data { varint(UInt64(n << 3 | 2)) + varint(UInt64(d.count)) + d }
    static func field(_ n: Int, _ s: String) -> Data { field(n, Data(s.utf8)) }

    static func decode(_ d: Data) -> Fields? {
        let b = [UInt8](d)
        var out: Fields = [:]
        var i = 0
        func readVarint() -> UInt64? {
            var shift: UInt64 = 0, v: UInt64 = 0
            while i < b.count, shift <= 63 {
                let x = b[i]; i += 1
                v |= UInt64(x & 0x7f) << shift
                if x & 0x80 == 0 { return v }
                shift += 7
            }
            return nil
        }
        parse: while i < b.count {
            guard let key = readVarint() else { break }
            let n = Int(key >> 3), wire = key & 7
            guard n > 0 else { break }
            switch wire {
            case 0: guard let v = readVarint() else { break parse }; out[n, default: []].append(.int(v))
            case 1: guard i + 8 <= b.count else { break parse }; out[n, default: []].append(.bytes(Data(b[i..<i + 8]))); i += 8
            case 2:
                guard let len = readVarint(), i + Int(len) <= b.count else { break parse }
                out[n, default: []].append(.bytes(Data(b[i..<i + Int(len)]))); i += Int(len)
            case 5: guard i + 4 <= b.count else { break parse }; out[n, default: []].append(.bytes(Data(b[i..<i + 4]))); i += 4
            default: break parse
            }
        }
        return out.isEmpty && !b.isEmpty ? nil : out
    }

    /// 只描述结构（字段号:线型），不含任何内容，供日志定位
    static func shape(_ d: Data) -> String {
        guard let f = decode(d) else { return "undecodable(\(d.count))" }
        return f.keys.sorted().map { k in
            let v = f[k]!.first!
            if case .int(let x) = v { return "\(k)=\(x < 100000 ? String(x) : "big")" }
            return "\(k):b\(v.data?.count ?? 0)"
        }.joined(separator: ",")
    }
}

extension DYPB.Fields {
    func int(_ n: Int) -> UInt64? { self[n]?.first?.int }
    func data(_ n: Int) -> Data? { self[n]?.first?.data }
    func string(_ n: Int) -> String? { self[n]?.first?.string }
    func sub(_ n: Int) -> DYPB.Fields? { data(n).flatMap(DYPB.decode) }
}

// MARK: - 数据

struct DYIMConversation: Equatable {
    let id: String          // 与网页 React 里的 conversation.id 一致（DYConversationRow.id = "conversation:" + id）
    let shortID: UInt64
    let type: Int           // 1 单聊 / 2 群聊
    let ticket: String      // 发消息要带的会话票据
    let name: String
    /// 以下字段来自 ConversationInfoV2（core_info=50 / setting_info=51）与 init 同步里的最后一条消息
    var avatar: String = ""         // 群头像（core_info.icon）
    var badge: Int = 0              // 未读角标（10 badge_count）
    var readBadge: Int = 0          // 已读到的角标（setting_info.read_badge_count）
    var pinned = false              // setting_info.stick_on_top
    var muted = false               // setting_info.mute
    var peerUID: UInt64 = 0         // 单聊对方 uid（会话 id 0:1:a:b 里不是自己的那个）
    var peerSec: String = ""        // 单聊对方 sec_uid（最后一条消息若由对方发出，取 sec_sender）
    var last: DYIMMessage?          // 最后一条消息
    var participants: [(uid: UInt64, sec: String)] = []
    var mode = 0                         // core_info.mode（16）：非 0 = 陌生人关系会话
    var coreExt: [String: String] = [:]  // core_info.ext（11）
    var settingExt: [String: String] = [:] // setting_info.ext（9）
    var onlySystem = true                // 随 init 下发的消息全是系统提示（或没有消息）

    /// 官方私信页主列表的过滤（照网页 IM 的 sortedConversationIdList）：
    /// 折叠会话进「折叠箱」、不是本 App 可见的不显示、「陌生人待回复」且只有系统提示的不显示
    var hiddenInMainList: Bool {
        if settingExt["a:s_is_folded"] == "1" { return true }
        if let apps = coreExt["a:visible_app_id"], !apps.isEmpty,
           !apps.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).contains("6383") { return true }
        if type == 1, mode != 0, onlySystem { return true }
        return false
    }
    static func == (a: DYIMConversation, b: DYIMConversation) -> Bool {
        a.id == b.id && a.ticket == b.ticket && a.badge == b.badge && a.readBadge == b.readBadge && a.pinned == b.pinned
            && a.muted == b.muted && a.last == b.last && a.name == b.name && a.avatar == b.avatar
    }
    var unread: Int { max(0, badge - readBadge) }
}

struct DYIMMessage: Equatable, Identifiable {
    let serverID: UInt64
    let type: Int           // 7 = 普通消息（content 里 aweType 区分文字/视频卡等）
    let sender: UInt64
    let createdMS: UInt64
    let content: String     // JSON 原文
    var secSender: String = ""
    var index: UInt64 = 0           // index_in_conversation（翻页游标）
    var indexV2: UInt64 = 0         // index_in_conversation_v2（已读上报用）
    var status: Int = 0             // 12 status
    var clientID: String = ""       // ext s:client_message_id
    var ext: [String: String] = [:]
    /// 系统提示（SYSTEM=1 / SYSTEM_COMPAT=1006 / 服务端下发）：如「对方回复或关注你之前，只能发送一条文字消息」
    var isSystem: Bool { type == 1 || type == 1006 || ext["a:is_server"] == "true" }
    /// 同官方 Message.visible：服务端禁用(status=1)、特殊消息(≥50000)不显示；s:visible / s:invisible 名单按自己 uid 判断
    func visible(to me: UInt64) -> Bool {
        if status == 1 || type >= 50000 { return false }
        guard me > 0 else { return true }
        let mine = String(me)
        if let v = ext["s:visible"], !v.isEmpty { return v.split(separator: ",").contains { $0 == mine } }
        if let v = ext["s:invisible"], !v.isEmpty { return !v.split(separator: ",").contains { $0 == mine } }
        return true
    }
    var id: String { serverID > 0 ? String(serverID) : clientID }
    /// 列表行标识：本地「发送中」气泡和服务端回来的同一条共用 client_message_id，换成正式消息时不重建、不闪
    var rowKey: String { clientID.isEmpty ? id : "c:" + clientID }
    /// 本地发送状态（只在自己刚发的气泡上）：-1 发送中 / -2 没发出去 / -3 结果未确认
    static let sending = -1, sendFailed = -2, sendUnconfirmed = -3
    var json: [String: Any] {
        guard let d = content.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }
    var text: String? { json["text"] as? String }

    /// 消息内容分类（抖音 aweType）：只解析界面要画的几类，其余按「未支持」显示提示
    enum Body: Equatable {
        case text(String)
        case sticker(url: URL?, width: Int, height: Int)
        /// 私信图片：服务端存的是 AES-256-GCM 加密文件，skey 为十六进制密钥（同官方 imageDecryptor）
        case image(url: URL?, width: Int, height: Int, skey: String)
        case video(itemID: String, cover: URL?, title: String, author: String, width: Int, height: Int)
        case recalled
        case system(String)
        case unsupported(Int)
    }
    var body: Body {
        let o = json
        let awe = (o["aweType"] as? NSNumber)?.intValue ?? 0
        func url(_ key: String) -> URL? {
            let d = o[key] as? [String: Any]
            return ((d?["url_list"] as? [String])?.first).flatMap(URL.init(string:))
        }
        func int(_ key: String) -> Int { (o[key] as? NSNumber)?.intValue ?? 0 }
        if isSystem {
            let t = (o["text"] as? String) ?? (o["tips"] as? String) ?? (o["hint_content"] as? String) ?? ""
            return .system(t.isEmpty ? "[系统消息]" : t)
        }
        if type == 7 || awe == 700 || awe == 0, let t = o["text"] as? String { return .text(t) }
        switch awe {
        case 500...599:
            return .sticker(url: url("url"), width: int("width"), height: int("height"))
        case 800, 801, 802, 803:
            let id = o["itemId"] as? String ?? (o["itemId"] as? NSNumber)?.stringValue ?? ""
            return .video(itemID: id, cover: url("cover_url") ?? url("content_thumb"),
                          title: o["content_title"] as? String ?? "", author: o["content_name"] as? String ?? "",
                          width: int("cover_width"), height: int("cover_height"))
        case 11054, 11055:
            // 团购 / 地点视频卡（LIFE_MSG_VIDEO_POI）：item_id + cover_url + description
            let cover = o["cover_url"] as? [String: Any]
            let id = o["item_id"] as? String ?? (o["item_id"] as? NSNumber)?.stringValue ?? ""
            return .video(itemID: id, cover: ((cover?["url_list"] as? [String])?.first).flatMap(URL.init(string:)),
                          title: o["description"] as? String ?? "", author: "",
                          width: (cover?["width"] as? NSNumber)?.intValue ?? 0, height: (cover?["height"] as? NSNumber)?.intValue ?? 0)
        case 2702, 2701, 2703, 2704:
            let r = o["resource_url"] as? [String: Any] ?? [:]
            let list = (r["origin_url_list"] as? [String]) ?? (r["large_url_list"] as? [String]) ?? (r["medium_url_list"] as? [String]) ?? (r["url_list"] as? [String]) ?? []
            let w = int("cover_width") > 0 ? int("cover_width") : (r["width"] as? NSNumber)?.intValue ?? 0
            let h = int("cover_height") > 0 ? int("cover_height") : (r["height"] as? NSNumber)?.intValue ?? 0
            return .image(url: list.first.flatMap(URL.init(string:)), width: w, height: h, skey: r["skey"] as? String ?? "")
        case 10500:
            let id = o["itemId"] as? String ?? (o["itemId"] as? NSNumber)?.stringValue ?? ""
            let comment = o["comment"] as? String ?? ""
            return .video(itemID: id, cover: url("cover_url") ?? url("content_thumb"),
                          title: comment.isEmpty ? (o["aweme_title"] as? String ?? "") : "评论：" + comment,
                          author: o["comment_user_name"] as? String ?? "", width: 9, height: 16)
        case 100140:
            let template = ((o["locale_resources"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            func names(_ key: String) -> String {
                ((o[key] as? [[String: Any]]) ?? []).compactMap { $0["nickname"] as? String }.joined(separator: "、")
            }
            guard !template.isEmpty else { return .system("[群通知]") }
            return .system(template.replacingOccurrences(of: "{0}", with: names("active_users"))
                .replacingOccurrences(of: "{1}", with: names("passive_users")))
        default:
            if type == 15, let hello = o["hello_text"] as? String { return .system("[打招呼] " + hello) }
            if type == 15, let hint = o["hint_text"] as? String, !hint.isEmpty { return .system(hint) }
            if let id = o["itemId"] as? String ?? (o["itemId"] as? NSNumber)?.stringValue, !id.isEmpty,
               o["content_title"] != nil || o["cover_url"] != nil {
                return .video(itemID: id, cover: url("cover_url") ?? url("content_thumb"),
                              title: o["content_title"] as? String ?? "", author: o["content_name"] as? String ?? "",
                              width: int("cover_width"), height: int("cover_height"))
            }
            if o["room_id"] != nil {
                let owner = o["room_owner_name"] as? String ?? ""
                let title = o["push_detail"] as? String ?? ""
                return .system("[直播] " + ([owner, title].filter { !$0.isEmpty }.joined(separator: "：")))
            }
            if let d = (o["description"] as? String) ?? (o["push_detail"] as? String), !d.isEmpty { return .system(d) }
            if let t = o["text"] as? String, !t.isEmpty { return .text(t) }
            if let tip = (o["tips"] as? String) ?? (o["hint_content"] as? String), !tip.isEmpty { return .system(tip) }
            return .unsupported(awe)
        }
    }
    /// 分享卡片里带的作者标识：作品被作者隐藏、详情拿不到时，仍可用它打开作者主页
    var sharedAuthorIDs: (sec: String, uid: String) {
        let o = json
        func str(_ keys: [String]) -> String {
            for k in keys {
                if let v = o[k] as? String, !v.isEmpty { return v }
                if let v = (o[k] as? NSNumber)?.stringValue, !v.isEmpty, v != "0" { return v }
            }
            return ""
        }
        return (str(["sec_uid", "secUid", "sec_user_id", "author_sec_uid"]), str(["uid", "user_id", "author_id", "author_user_id"]))
    }
    /// 会话列表里的一行预览
    var preview: String {
        switch body {
        case .text(let t): t
        case .sticker: "[表情]"
        case .image: "[图片]"
        case .video(_, _, let title, _, _, _): title.isEmpty ? "[视频]" : "[视频] " + title
        case .recalled: "[已撤回]"
        case .system(let t): t
        case .unsupported: "[消息]"
        }
    }
}

/// 抖音用户（私信头像 / 昵称）
struct DYIMUser: Codable, Equatable {
    let uid: String
    let sec: String
    let name: String
    let avatar: String
    /// 我是否关注对方（0 未关注 / 1 已关注 / 2 互关…）、对方是否关注我；同官方私信页 usersInfoStore 的字段。nil = 接口没给
    var follow: Int? = nil
    var follower: Int? = nil
}

/// 一条已发出消息在服务端的可见状态。回执只说明「服务端收下了」，不代表对方能看到。
enum DYIMDelivery: String {
    /// 服务端有我这条，且对方可见（status 正常 + 不在 s:invisible 名单里）
    case delivered
    /// 服务端有我这条，但对方看不到（审核中 / status=1 / s:visible 只列了自己）
    case held
    /// 服务端查不到我这条（回执是假的，或消息被丢弃）
    case missing
}

/// 一次发送的凭据：服务端 id + 自己生成的 client_message_id，用来做精确核对
struct DYIMSendResult {
    let serverID: UInt64
    let clientID: String
    let sentAt: UInt64
}

/// 发送前的聊天记录基线。
/// 回读核对时必须把「发送前就已经存在的消息」排除掉，否则正文相同的旧消息（例如昨天/今天早些时候
/// 也发过「打个卡」）会被当成这一次发送成功的证据——这正是「界面显示成功、对方其实没收到」的来源之一。
struct DYIMMessageBaseline {
    let serverIDs: Set<UInt64>
    let clientIDs: Set<String>
    static let empty = DYIMMessageBaseline(serverIDs: [], clientIDs: [])
}

enum DYIMError: LocalizedError {
    case noLogin, badResponse(String), rejected(String), unconfirmed
    /// 本地所有 Cookie 罐均无有效 sessionid（本地同步/未加载问题）
    case noLocalCookie(String)
    /// 服务端明确拒绝该 session（带真实状态码、消息与通道），需要退出重登
    case sessionRejected(code: Int, msg: String, via: String)
    /// 服务端对这次发送回了 `{"decision":"KICK"}`：之后这份登录会被作废（所有请求回 unexepcted session length）
    case sessionKicked

    var isAuthFatal: Bool {
        switch self {
        case .sessionRejected, .sessionKicked: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .noLogin: "未登录抖音"
        case .noLocalCookie(let diag): "本地未同步登录态(\(diag))，请打开抖音页刷新"
        case .sessionRejected(let code, let msg, let via): "私信会话已失效[\(code):\(msg)/\(via)]，请在设置退出重登"
        case .badResponse(let s): "私信接口返回异常（\(s)）"
        case .rejected(let s): "抖音没有接受这条消息（\(s)）"
        case .unconfirmed: "发送结果未确认，请先查看聊天记录"
        case .sessionKicked: "抖音把这次发送判为异常，登录已被作废"
        }
    }
}

struct DYIMStranger {
    let id: String
    let shortID: UInt64
    let unread: Int
    var last: DYIMMessage?
    var peerUID: UInt64 = 0
    var peerSec = ""
}

// MARK: - 客户端

@MainActor
final class DYNativeIM {
    static let shared = DYNativeIM()
    static let host = "https://imapi.douyin.com"
    enum Cmd: Int {
        case send = 100, messages = 301, deleteConversation = 603, info = 610, deleteMessage = 701
        case setSetting = 921, strangerList = 1001, markRead = 2002, initSync = 2043
        /// 请求体在 RequestBody 里的字段号。多数与命令号相同；已读上报 V3（2002）仍用 mark_conversation_read_body（604），
        /// 陌生人会话列表（1001）用 get_stranger_conversation_body（1000）——照官方私信网页 IM SDK 的 protobuf 定义
        var bodyField: Int {
            switch self {
            case .markRead: 604
            case .strangerList: 1000
            default: rawValue
            }
        }
    }
    static let paths: [Cmd: String] = [.send: "/v1/message/send", .messages: "/v1/message/get_by_conversation",
                                       .info: "/v2/conversation/get_info_list", .initSync: "/v1/message/get_message_by_init",
                                       .deleteConversation: "/v1/conversation/delete", .deleteMessage: "/v1/message/delete",
                                       .setSetting: "/v1/conversation/set_setting_info", .markRead: "/v3/conversation/mark_read",
                                       .strangerList: "/v1/stranger/get_conversation_list"]

    private var seq = UInt64(10000 + Int(Date().timeIntervalSince1970) % 50000)
    private(set) var selfUID: UInt64 = 0

    /// 当服务端回包偶发未附带 field 13 时，允许用已验证的数值型账号 uid 兜底
    func setFallbackSelfUID(_ uid: UInt64) {
        if selfUID == 0 && uid > 0 { selfUID = uid }
    }
    /// 会话缓存（id → 会话），拿票据用
    private(set) var conversations: [String: DYIMConversation] = [:]
    #if DEBUG
    var debugLastInitItem: Data?
    #endif

    /// 信封（cb_req.proto Request）。逐字段照官方私信网页抓包
    /// 1 cmd / 2 seq / 3 "0.1.8" / 4 "" / 5 refer=3 / 6 0 / 7 build / 8 body / 9 "0" / 11 douyin_pc / 14 "360000" /
    /// 15 headers（发送时 identity_security_* 在最前）/ 18 auth_type=1 / 21 douyin_web / 22 web_sdk。
    /// 环境字段与私信网页本身一致（UA = 网页 UA、browser_platform = navigator.platform、屏幕 = 真实尺寸、referer 空）。
    private func envelope(_ cmd: Cmd, _ payload: Data, identity: (token: String, deviceID: String)? = nil) -> Data {
        seq += 1
        let ua = DouyinWeb.userAgent
        var meta: [(String, String)] = []
        if let identity {
            meta.append(("identity_security_token", #"{"token":"\#(identity.token)"}"#))
            meta.append(("identity_security_device_id", identity.deviceID))
            meta.append(("identity_security_aid", ""))
        }
        // 设备指纹与 Mac Safari UA 及 DYNative.safariParams 严格对齐（禁止 Mac UA 配 "iPhone" / 手机屏幕尺寸的跨端分裂画像）
        meta += [
            ("session_aid", "6383"), ("session_did", "0"), ("app_name", "douyin_pc"), ("priority_region", "cn"),
            ("user_agent", ua), ("cookie_enabled", "true"), ("browser_language", "zh-CN"),
            ("browser_platform", "MacIntel"), ("browser_name", "Mozilla"),
            ("browser_version", String(ua.dropFirst("Mozilla/".count))), ("browser_online", "true"),
            ("screen_width", "1440"), ("screen_height", "900"),
            ("referer", ""), ("timezone_name", "Asia/Shanghai"), ("deviceId", "0"), ("is-retry", "0"),
        ]
        var d = DYPB.field(1, UInt64(cmd.rawValue)) + DYPB.field(2, seq) + DYPB.field(3, "0.1.8") + DYPB.field(4, "")
        d += DYPB.field(5, 3) + DYPB.field(6, 0) + DYPB.field(7, "0d50935:feat/pc-im-group")
        d += DYPB.field(8, DYPB.field(cmd.bodyField, payload)) + DYPB.field(9, "0") + DYPB.field(11, "douyin_pc")
        d += DYPB.field(14, "360000")
        for (k, v) in meta { d += DYPB.field(15, DYPB.field(1, k) + DYPB.field(2, v)) }
        d += DYPB.field(18, 1) + DYPB.field(21, "douyin_web") + DYPB.field(22, "web_sdk")
        return d
    }

    /// 私信网页（同一 WebKit 存储）里的票据：网页 SDK 与服务端协商的那套（HMAC sign-type 1）。
    /// 私信服务认的是这套设备身份；用原生扫码那把 ECDSA 密钥签会变成「同一会话两台设备」，几条后作废登录。
    private func webTicket() async -> DYTicketBundle? {
        #if DEBUG
        if let web = DouyinBridge.primary?.web {
            let js = """
            (() => { const out = [];
              for (let i = 0; i < localStorage.length; i++) { const k = localStorage.key(i); if (!/security|ticket|crypt|bd_|protect|ecdh/i.test(k) || /tea_sdk/.test(k)) continue;
                const v = localStorage.getItem(k) || ''; let inner = '';
                const page = location.pathname;
                try { const o = JSON.parse(v); const d = typeof o.data === 'string' ? JSON.parse(o.data) : (o.data || o);
                      inner = Object.keys(d || {}).map(x => x + ':' + String(d[x] ?? '').length).join(','); } catch (e) {}
                out.push(k + '=' + v.length + ' {' + inner + '}'); }
              return location.pathname + ' :: ' + out.join(' | '); })()
            """
            if let r = try? await web.evaluateJavaScript(js) as? String { DYLiveModel.log("DDNATIVEIM ls \(r.prefix(1200))") }
        }
        #endif
        return await DYTicketStore.load(from: DouyinBridge.primary?.web)
    }

    /// 私信网页发请求带的 cookie（WebKit 共享存储），与网页一致
    private func webCookies() async -> String {
        let all = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        var map: [String: String] = [:]
        for c in all where c.domain == "www.douyin.com" { map[c.name] = c.value }
        for c in all where c.domain == ".douyin.com" || c.domain == "douyin.com" { map[c.name] = c.value }
        return map.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
    }

    /// 私信发送前要取的短时身份安全令牌（scene=web_im），缓存 240 秒。请求头逐项照私信网页抓包。
    private var identityCache: (token: String, deviceID: String, at: Date)?

    /// 换账号：会话票据、自己的 uid、身份令牌都属于上一个账号，全部作废
    func resetForAccountChange() {
        selfUID = 0
        conversations = [:]
        identityCache = nil
    }
    func identityToken(force: Bool = false) async throws -> (token: String, deviceID: String) {
        if !force, let c = identityCache, Date().timeIntervalSince(c.at) < 240 { return (c.token, c.deviceID) }
        let path = "/passport/safe/get_identity_security_token/"
        guard let tb = await webTicket(), let tg = DYTicketGuard.headers(tb, path: path) else { throw DYIMError.rejected("网页票据未就绪") }
        let ck = await DYNativeCookies.load()
        guard !(ck.map["sessionid"] ?? "").isEmpty else { throw DYIMError.noLogin }
        let trace = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        var pairs: [(String, String)] = [
            ("passport_jssdk_version", "4.2.3"), ("passport_jssdk_type", "lite"), ("is_from_ttaccountsdk", "1"), ("aid", "6383"),
            ("language", "zh"), ("scene", "web_im"), ("auto_retry_req", "0"), ("skip_verify", "false"),
            ("identity_token_force_get_tag", "0"), ("biz_trace_id", trace), ("id_token_version", "1.2.10"),
        ]
        if let ms = ck.map["msToken"], !ms.isEmpty { pairs.append(("msToken", ms)) }
        let ua = DouyinWeb.userAgent
        let qs = DYNative.query(pairs)
        let url = URL(string: DYNative.host + path + "?" + qs + "&a_bogus=" + DYNative.enc(DYABogus.sign(query: qs, userAgent: ua)))!
        var r = URLRequest(url: url)
        r.setValue(ua, forHTTPHeaderField: "User-Agent")
        r.setValue("application/json, text/javascript", forHTTPHeaderField: "Accept")
        r.setValue(DYNative.host + "/chat?isPopup=1", forHTTPHeaderField: "Referer")
        r.setValue(trace, forHTTPHeaderField: "x-tt-passport-trace-id")
        if let csrf = ck.map["passport_csrf_token"] ?? ck.map["passport_csrf_token_default"], !csrf.isEmpty {
            r.setValue(csrf, forHTTPHeaderField: "x-tt-passport-csrf-token")
        }
        if !DYDtrait.session.isEmpty { r.setValue(DYDtrait.session, forHTTPHeaderField: "x-tt-session-dtrait") }
        for (k, v) in tg { r.setValue(v, forHTTPHeaderField: k) }
        r.setValue(await webCookies(), forHTTPHeaderField: "Cookie")
        let (data, resp) = try await DYNative.session.data(for: r)
        let http = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let dd = o?["data"] as? [String: Any]
        let token = dd?["identity_security_token"] as? String ?? ""
        let did = dd.flatMap { $0["device_id"].map { "\($0)" } } ?? ""
        DYLiveModel.log("DDNATIVEIM identity http=\(http) msg=\(o?["message"] as? String ?? "-") err=\(dd?["error_code"].map { "\($0)" } ?? "-") token=\(token.count) did=\(did.count)")
        guard !token.isEmpty else { throw DYIMError.rejected("身份令牌未下发") }
        identityCache = (token, did, Date())
        return (token, did)
    }


    /// 在隐藏网页（www.douyin.com）里发一个 XHR：网页安全 SDK 会像官方页面一样自动补票据签名、a_bogus、msToken。
    /// 私信服务认的是网页 SDK 那套设备身份（其私钥在网页里不可导出），所以发送必须经由它签名。
    /// 返回 (HTTP 状态, 响应字节, SDK 加的请求头名)。
    private func pageXHR(_ url: String, method: String, body: Data?, accept: String, extra: [String: String] = [:]) async throws -> (Int, Data, [String]) {
        // 优先私信网页（/chat，官方发私信的那一页：IM SDK 已初始化、长连接在线），没有再退到签名页
        let candidates = [DouyinWeb.chatWeb, DouyinBridge.primary?.web].compactMap { $0 }
        guard let web = candidates.first(where: { $0.url?.host == "www.douyin.com" }) else { throw DYIMError.rejected("网页未就绪") }
        DYLiveModel.log("DDNATIVEIM page=\(web.url?.path ?? "-")")
        let js = """
        const bin = b => { if (!b) return null; const s = atob(b); const u = new Uint8Array(s.length); for (let i = 0; i < s.length; i++) u[i] = s.charCodeAt(i); return u; };
        const enc = buf => { if (!buf) return ''; const u = new Uint8Array(buf); let s = ''; for (let i = 0; i < u.length; i++) s += String.fromCharCode(u[i]); return btoa(s); };
        const x = new XMLHttpRequest(); const names = [];
        // extra 里给定的票据头是「最终值」：安全 SDK 之后再设同名头一律改回、client-data 丢弃（照官方 IM SDK 实际发出的形态）
        const forced = {}; for (const [k, v] of Object.entries(extra || {})) if (/^bd-ticket-guard-/.test(k)) forced[k] = v;
        const lock = Object.keys(forced).length > 0;
        const set = x.setRequestHeader;
        x.setRequestHeader = function (k, v) {
          const n = String(k).toLowerCase(); names.push(n);
          if (lock && n === 'bd-ticket-guard-client-data') return;
          if (lock && n in forced) { if (this.__ddSet && this.__ddSet[n]) return; (this.__ddSet = this.__ddSet || {})[n] = 1; return set.call(this, k, forced[n]); }
          return set.apply(this, arguments);
        };
        return await new Promise(ok => {
          x.open(method, url, true); x.withCredentials = true; x.responseType = 'arraybuffer';
          x.setRequestHeader('accept', accept);
          for (const [k, v] of Object.entries(extra || {})) x.setRequestHeader(k, v);
          if (body) x.setRequestHeader('content-type', 'application/x-protobuf');
          x.onloadend = () => ok(JSON.stringify({ s: x.status, b: enc(x.response), h: names }));
          x.timeout = 15000; x.ontimeout = () => ok(JSON.stringify({ s: -2, b: '', h: names }));
          x.send(bin(body));
        });
        """
        let r = try await web.callAsyncJavaScript(js, arguments: ["url": url, "method": method, "body": body?.base64EncodedString() as Any, "accept": accept, "extra": extra], contentWorld: .page)
        guard let str = r as? String, let d = str.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw DYIMError.badResponse("页面请求无返回") }
        let status = o["s"] as? Int ?? -1
        let bytes = Data(base64Encoded: o["b"] as? String ?? "") ?? Data()
        let names = o["h"] as? [String] ?? []
        return (status, bytes, names)
    }

    /// 官方私信网页在原生扫码登录的会话下实际发出的票据头
    /// 公钥空、sign-type 0、没有 client-data——即「不带票据签名」。网页安全 SDK 若自行补签，用的是跟这次登录不匹配的网页密钥，
    /// 服务端判定异常直接作废登录。预先设好这几个头，SDK 看到已存在就不再补签。
    static let officialGuardHeaders: [String: String] = [
        "bd-ticket-guard-ree-public-key": "", "bd-ticket-guard-version": "2",
        "bd-ticket-guard-web-sign-type": "0", "bd-ticket-guard-web-version": "2",
    ]

    /// 身份令牌（经网页 SDK 签名）
    func identityTokenViaPage(force: Bool = false) async throws -> (token: String, deviceID: String) {
        if !force, let c = identityCache, Date().timeIntervalSince(c.at) < 240 { return (c.token, c.deviceID) }
        let trace = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        let pairs: [(String, String)] = [
            ("passport_jssdk_version", "4.2.3"), ("passport_jssdk_type", "lite"), ("is_from_ttaccountsdk", "1"), ("aid", "6383"),
            ("language", "zh"), ("scene", "web_im"), ("auto_retry_req", "0"), ("skip_verify", "false"),
            ("identity_token_force_get_tag", "0"), ("biz_trace_id", trace), ("id_token_version", "1.2.10"),
        ]
        // passport 接口的 msToken / a_bogus / csrf / trace 头是 passport SDK 自己加的（不经 XHR 钩子），这里照官方补齐
        let ck = await DYNativeCookies.load()
        var q = pairs
        if let ms = ck.map["msToken"], !ms.isEmpty { q.append(("msToken", ms)) }
        let qs = DYNative.query(q)
        let full = qs + "&a_bogus=" + DYNative.enc(DYABogus.sign(query: qs, userAgent: DouyinWeb.userAgent))
        var extra = Self.officialGuardHeaders
        extra["x-tt-passport-trace-id"] = trace
        if let csrf = ck.map["passport_csrf_token"] ?? ck.map["passport_csrf_token_default"], !csrf.isEmpty { extra["x-tt-passport-csrf-token"] = csrf }
        let (http, data, names) = try await pageXHR(DYNative.host + "/passport/safe/get_identity_security_token/?" + full,
                                                   method: "GET", body: nil, accept: "application/json, text/javascript", extra: extra)
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let dd = o?["data"] as? [String: Any]
        let token = dd?["identity_security_token"] as? String ?? ""
        let did = dd.flatMap { $0["device_id"].map { "\($0)" } } ?? ""
        DYLiveModel.log("DDNATIVEIM identity via=page http=\(http) msg=\(o?["message"] as? String ?? "-") token=\(token.count) did=\(did.count) sdkHeaders=\(names.filter { $0.hasPrefix("bd-") || $0.hasPrefix("x-") }.joined(separator: ","))")
        guard !token.isEmpty else { throw DYIMError.rejected("身份令牌未下发") }
        identityCache = (token, did, Date())
        return (token, did)
    }

    /// 回包是一小段 JSON 且 decision 为 KICK（不是 protobuf）：服务端已把这份登录判为异常
    nonisolated static func isKickDecision(_ data: Data) -> Bool {
        guard data.count <= 128,
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = o["decision"] as? String else { return false }
        return d.uppercased() == "KICK"
    }

    /// 发命令（经网页 SDK 签名）。返回解出的顶层字段；网络/页面失败原样抛出。
    /// 仅原生扫码登录会话（DYNativeTicket.hasTicket）才传 officialGuardHeaders；
    /// 网页登录会话必须传空 extra，严禁剥离或覆写网页安全 SDK 自动注入的 bd-ticket-guard 签名头。
    private func sendViaPage(_ cmd: Cmd = .send, _ payload: Data, identity: (token: String, deviceID: String)?) async throws -> DYPB.Fields {
        // verifyFp / fp / msToken / a_bogus 由网页安全 SDK 自己补（抓包确认），这里不加，免得重复
        let url = Self.host + Self.paths[cmd]!
        let body = envelope(cmd, payload, identity: identity)
        let guardHeaders = DYNativeTicket.hasTicket ? Self.officialGuardHeaders : [:]
        let t0 = Date()
        let (http, data, names) = try await pageXHR(url, method: "POST", body: body, accept: "application/x-protobuf", extra: guardHeaders)
        DYLiveModel.log("DDNATIVEIM cmd=\(cmd.rawValue) via=page http=\(http) bytes=\(data.count) ms=\(Int(Date().timeIntervalSince(t0) * 1000)) sdkHeaders=\(names.filter { $0.hasPrefix("bd-") || $0.hasPrefix("x-") }.joined(separator: ","))")
        if data.count <= 64 { DYLiveModel.log("DDNATIVEIM cmd=\(cmd.rawValue) resp hex=\(data.map { String(format: "%02x", $0) }.joined()) shape=\(DYPB.shape(data))") }
        if http == 200, Self.isKickDecision(data) {
            DYAccountStore.diagLog(stage: "CHAT_ENTER", cause: "SERVER_KICK", sid: await DYLoginState.sessionValue(), uid: DYAccountStore.shared.currentID, net: "KICK")
            throw DYIMError.sessionKicked
        }
        guard http == 200, let top = DYPB.decode(data) else { throw DYIMError.badResponse("HTTP \(http)") }
        let status = top.int(3) ?? 0
        let msg = String((top.string(4) ?? "").prefix(60)).filter { $0.isASCII }
        DYLiveModel.log("DDNATIVEIM cmd=\(cmd.rawValue) via=page status=\(status) msg=\(msg)")
        if status != 0 {
            let lower = msg.lowercased()
            if lower.contains("session") || lower.contains("not login") || lower.contains("unlogin") {
                throw DYIMError.sessionRejected(code: Int(status), msg: msg, via: "xhr")
            }
            throw DYIMError.rejected("\(status) \(msg)")
        }
        if let uid = top.int(13), uid > 0 { selfUID = uid }
        return top.sub(6)?.sub(cmd.bodyField) ?? [:]
    }

    private static func isReadOnly(_ cmd: Cmd) -> Bool {
        cmd == .initSync || cmd == .messages || cmd == .info || cmd == .strangerList
    }

    private func hasLiveDouyinWeb() -> Bool {
        let candidates = [DouyinWeb.chatWeb, DouyinBridge.primary?.web].compactMap { $0 }
        return candidates.contains { web in
            guard let host = web.url?.host?.lowercased() else { return false }
            return host == "douyin.com" || host.hasSuffix(".douyin.com")
        }
    }

    private func callURLSession(_ cmd: Cmd, _ payload: Data, snap: DYNativeCookies.Snapshot,
                                identity: (token: String, deviceID: String)?) async throws -> DYPB.Fields {
        let ck = (header: snap.header, map: snap.map)
        let path = Self.paths[cmd]!
        var urlString = Self.host + path
        var r: URLRequest
        if cmd == .send {
            // 发送：逐项照私信网页抓包。签名用网页那套票据（HMAC sign-type 1），拿不到就不发
            guard let tb = await webTicket(), let tg = DYTicketGuard.headers(tb, path: path) else { throw DYIMError.rejected("网页票据未就绪") }
            let ua = DouyinWeb.userAgent
            var pairs: [(String, String)] = []
            if let fp = ck.map["s_v_web_id"], !fp.isEmpty { pairs += [("verifyFp", fp), ("fp", fp)] }
            if let ms = ck.map["msToken"], !ms.isEmpty { pairs.append(("msToken", ms)) }
            let qs = DYNative.query(pairs)
            urlString += "?" + qs + (qs.isEmpty ? "" : "&") + "a_bogus=" + DYNative.enc(DYABogus.sign(query: qs, userAgent: ua))
            r = URLRequest(url: URL(string: urlString)!)
            r.setValue(ua, forHTTPHeaderField: "User-Agent")
            r.setValue("https://www.douyin.com", forHTTPHeaderField: "Origin")
            r.setValue("https://www.douyin.com/", forHTTPHeaderField: "Referer")
            r.setValue("application/x-protobuf", forHTTPHeaderField: "Accept")
            r.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
            if !DYDtrait.session.isEmpty { r.setValue(DYDtrait.session, forHTTPHeaderField: "x-tt-session-dtrait") }
            for (k, v) in tg { r.setValue(v, forHTTPHeaderField: k) }
            r.setValue(await webCookies(), forHTTPHeaderField: "Cookie")
            #if DEBUG
            DDIMNativeCapture.record(r, body: envelope(cmd, payload, identity: identity), seqUsed: false)
            seq -= 1
            #endif
        } else {
            r = URLRequest(url: URL(string: urlString)!)
            for (k, v) in ["Accept": "application/x-protobuf", "Content-Type": "application/x-protobuf",
                           "Origin": "https://www.douyin.com", "Referer": "https://www.douyin.com/",
                           "User-Agent": DYNative.userAgent, "Cookie": ck.header] { r.setValue(v, forHTTPHeaderField: k) }
        }
        r.httpMethod = "POST"
        r.httpBody = envelope(cmd, payload, identity: identity)
        #if DEBUG
        if cmd == .send, DDIMNativeCapture.dry {
            DYLiveModel.log("DDNATIVEIM send dry-run recorded, not sent")
            throw DYIMError.rejected("dry-run")
        }
        #endif
        let t0 = Date()
        let (data, resp) = try await DYNative.session.data(for: r)
        let http = (resp as? HTTPURLResponse)?.statusCode ?? -1
        if http == 200, Self.isKickDecision(data) {
            DYAccountStore.diagLog(stage: "CHAT_ENTER", cause: "SERVER_KICK", sid: ck.map["sessionid"], uid: DYAccountStore.shared.currentID, net: "KICK")
            throw DYIMError.sessionKicked
        }
        guard http == 200, let top = DYPB.decode(data) else {
            DYLiveModel.log("DDNATIVEIM cmd=\(cmd.rawValue) http=\(http) undecodable bytes=\(data.count) ctype=\((resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? "-")")
            throw DYIMError.badResponse("HTTP \(http)")
        }
        let status = top.int(3) ?? 0
        let msg = top.string(4) ?? ""
        let safeMsg = String(msg.prefix(60)).filter { $0.isASCII }
        if cmd == .send { DYLiveModel.log("DDNATIVEIM send-top shape=\(DYPB.shape(data))") }
        DYLiveModel.log("DDNATIVEIM cmd=\(cmd.rawValue) via=\(snap.source.rawValue) status=\(status) msg=\(safeMsg) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
        if status != 0 {
            let lower = msg.lowercased()
            if lower.contains("session") || lower.contains("not login") || lower.contains("unlogin") {
                throw DYIMError.sessionRejected(code: Int(status), msg: safeMsg, via: snap.source.rawValue)
            }
            throw DYIMError.rejected("\(status) \(safeMsg)")
        }
        if let uid = top.int(13), uid > 0 { selfUID = uid }
        guard let inner = top.sub(6)?.sub(cmd.bodyField) else { return [:] }
        return inner
    }

    /// 发一条命令（三级自愈：主快照 → 强刷 WebKit Cookie 绕过失效原生罐 → 只读命令回退 WebView XHR 浏览器栈）。
    private func call(_ cmd: Cmd, _ payload: Data, identity: (token: String, deviceID: String)? = nil) async throws -> DYPB.Fields {
        let snap1 = await DYNativeCookies.loadSnapshot()
        var lastSessionErr: DYIMError?

        if !(snap1.map["sessionid"] ?? "").isEmpty {
            do {
                return try await callURLSession(cmd, payload, snap: snap1, identity: identity)
            } catch let err as DYIMError {
                if case .sessionRejected = err {
                    lastSessionErr = err
                    if snap1.source == .jar {
                        DYNativeCookies.markJarSessionRejected(snap1.map["sessionid"])
                    }
                } else {
                    throw err
                }
            }
        }

        // Stage 2: 绕过 Jar 与缓存，强制直读最新 WKWebsiteDataStore 重试一次（跨罐时剥离旧 identity）
        let snap2 = await DYNativeCookies.loadWebOnly(forceRefresh: true)
        let wkSid = snap2.map["sessionid"] ?? ""
        if !wkSid.isEmpty && (snap1.source == .jar || wkSid != (snap1.map["sessionid"] ?? "") || lastSessionErr == nil) {
            let safeIdentity = snap1.source == .jar ? nil : identity
            do {
                return try await callURLSession(cmd, payload, snap: snap2, identity: safeIdentity)
            } catch let err as DYIMError {
                if case .sessionRejected = err { lastSessionErr = err } else { throw err }
            }
        }

        // Stage 3: 只读拉取命令回退到真 WebView XHR (withCredentials=true)，严禁对写命令跨栈重发
        if Self.isReadOnly(cmd), hasLiveDouyinWeb() {
            do {
                return try await sendViaPage(cmd, payload, identity: nil)
            } catch let err as DYIMError {
                if case .sessionRejected = err { throw err }
                if let lastSessionErr { throw lastSessionErr }
                throw err
            }
        }

        if let lastSessionErr { throw lastSessionErr }
        let jarFlag = (DYCookieJar.shared.value("sessionid") ?? "").isEmpty ? 0 : 1
        let sidTTFlag = (snap2.map["sid_tt"] ?? "").isEmpty ? 0 : 1
        throw DYIMError.noLocalCookie("jar=\(jarFlag),wk=0,sid_tt=\(sidTTFlag)")
    }

    nonisolated private static func conversation(_ raw: Data) -> DYIMConversation? {
        guard let f = DYPB.decode(raw), let id = f.string(1), !id.isEmpty else { return nil }
        let core = f.sub(50), setting = f.sub(51)
        var c = DYIMConversation(id: id, shortID: f.int(2) ?? 0, type: Int(truncatingIfNeeded: f.int(3) ?? 0),
                                 ticket: f.string(4) ?? "", name: core?.string(5) ?? "")
        c.avatar = core?.string(7) ?? ""
        c.badge = Self.count(f.int(10) ?? 0)
        c.readBadge = Self.count(setting?.int(16) ?? 0)
        c.pinned = (setting?.int(7) ?? 0) != 0
        c.muted = (setting?.int(6) ?? 0) != 0
        c.mode = Int(truncatingIfNeeded: core?.int(16) ?? 0)
        c.coreExt = Self.map(core?[11])
        c.settingExt = Self.map(setting?[9])
        // first_page_participants（6）= ParticipantsPage{1: [Participant{1 user_id, 5 sec_uid}]}
        if let page = f.sub(6) {
            c.participants = (page[1] ?? []).compactMap { v in
                guard let p = v.data.flatMap(DYPB.decode), let uid = p.int(1) else { return nil }
                return (uid, p.string(5) ?? "")
            }
        }
        return c
    }

    /// MessageBody（字段号取自官方网页 IM SDK 的 protobuf 定义）
    nonisolated static func message(_ raw: Data) -> DYIMMessage? {
        guard let f = DYPB.decode(raw) else { return nil }
        var m = DYIMMessage(serverID: f.int(3) ?? 0, type: Int(truncatingIfNeeded: f.int(6) ?? 0), sender: f.int(7) ?? 0,
                            createdMS: f.int(10) ?? 0, content: f.string(8) ?? "")
        m.secSender = f.string(14) ?? ""
        m.index = f.int(4) ?? 0
        m.indexV2 = f.int(17) ?? 0
        m.status = Int(truncatingIfNeeded: f.int(12) ?? 0)
        m.ext = Self.map(f[9])
        m.clientID = m.ext["s:client_message_id"] ?? ""
        return m
    }

    /// protobuf map<string,string>（每项是 {1: key, 2: value}）
    nonisolated static func map(_ values: [DYPB.Value]?) -> [String: String] {
        var out: [String: String] = [:]
        for e in values ?? [] {
            guard let kv = e.data.flatMap(DYPB.decode), let k = kv.string(1) else { continue }
            out[k] = kv.string(2) ?? ""
        }
        return out
    }

    /// 单聊会话 id「0:1:<uidA>:<uidB>」里不是自己的那个 uid
    func peer(of conversationID: String) -> UInt64 {
        let parts = conversationID.split(separator: ":").compactMap { UInt64($0) }
        guard parts.count >= 4 else { return 0 }
        let a = parts[2], b = parts[3]
        return a == selfUID ? b : b == selfUID ? a : (selfUID == 0 ? 0 : a)
    }

    /// 全部会话（分页同步，最多 maxPages 页）
    func loadConversations(maxPages: Int = 20) async throws -> [DYIMConversation] {
        var out: [DYIMConversation] = [], seen = Set<String>()
        var cursor: UInt64 = 0
        for page in 0..<maxPages {
            // MessageByInitRequestBody：1 version / 2 page / 3 conv_limit / 4 msg_limit（同官方私信页）
            let payload = (cursor > 0 ? DYPB.field(1, cursor) : Data()) + DYPB.field(2, UInt64(page))
                + DYPB.field(3, 50) + DYPB.field(4, 5)
            let body = try await call(.initSync, payload)
            let raws = (body[1] ?? []).compactMap { $0.data }
            #if DEBUG
            if debugLastInitItem == nil { debugLastInitItem = raws.first }
            #endif
            // protobuf 解析放后台：一页 50 个会话 × 5 条消息，主线程解析会在进私信页时卡一下
            let me = selfUID
            let decoded = await Task.detached(priority: .userInitiated) { () -> [(DYIMConversation, [DYIMMessage])] in
                raws.compactMap { raw -> (DYIMConversation, [DYIMMessage])? in
                    guard let entry = DYPB.decode(raw), let head = entry.data(1),
                          let c = Self.conversation(head) else { return nil }
                    return (c, (entry[2] ?? []).compactMap { $0.data.flatMap(Self.message) })
                }
            }.value
            for item in decoded {
                var c = item.0
                guard seen.insert(c.id).inserted else { continue }
                // 2 = 该会话随 init 下发的消息（可能多条、顺序不定）：取时间最新的一条
                let msgs = item.1
                let shown = msgs.filter { $0.visible(to: me) }
                if let last = shown.max(by: { $0.createdMS < $1.createdMS }) { c.last = last }
                c.onlySystem = !shown.contains { !$0.isSystem }
                #if DEBUG
                DYLiveModel.log("DDNATIVEIM init conv=\(c.id.suffix(6)) msgs=\(msgs.count) shown=\(shown.count) mode=\(c.mode) sys=\(c.onlySystem)")
                #endif
                if c.type == 1 {
                    c.peerUID = peer(of: c.id)
                    if let p = c.participants.first(where: { $0.uid == c.peerUID }), !p.sec.isEmpty { c.peerSec = p.sec }
                    else if let last = c.last, last.sender == c.peerUID, !last.secSender.isEmpty { c.peerSec = last.secSender }
                }
                out.append(c)
            }
            let more = body.int(2) ?? 0
            cursor = body.int(3) ?? 0
            if more == 0 || cursor == 0 { break }
        }
        for c in out { conversations[c.id] = c }
        return out
    }

    /// 取一个会话（缓存没有就刷一遍列表）
    func conversation(_ id: String) async throws -> DYIMConversation? {
        if let c = conversations[id] { return c }
        _ = try await loadConversations()
        return conversations[id]
    }

    /// 某会话最近 limit 条消息（新→旧）
    func recentMessages(_ c: DYIMConversation, limit: Int = 30) async throws -> [DYIMMessage] {
        try await messagePage(c, before: 0, limit: limit).messages
    }

    /// 一页消息（新→旧）。before = 0 取最新一页；否则取 index_in_conversation 小于它的更早一页。
    /// MessagesInConversationRequestBody：1 conversation_id / 2 type / 3 short_id / 4 direction（0 旧）/ 5 anchor_index / 6 limit
    func messagePage(_ c: DYIMConversation, before: UInt64, limit: Int = 30) async throws -> (messages: [DYIMMessage], hasMore: Bool, next: UInt64) {
        let payload = DYPB.field(1, c.id) + DYPB.field(2, UInt64(c.type)) + DYPB.field(3, c.shortID)
            + DYPB.field(4, 0) + DYPB.field(5, before) + DYPB.field(6, UInt64(limit))
        let body = try await call(.messages, payload)
        let list = (body[1] ?? []).compactMap { $0.data.flatMap(Self.message) }
        let next = body.int(2) ?? (list.map(\.index).min() ?? 0)
        return (list, (body.int(3) ?? 0) != 0, next)
    }

    // MARK: 用户资料（头像 / 昵称）

    private var userCache: [String: DYIMUser] = [:]
    private var userCacheLoaded = false
    /// 本次启动已从接口拿到关注关系的 uid
    private var followFresh = Set<String>()
    private static var userCacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("im-users.json")
    }
    func cachedUser(uid: UInt64) -> DYIMUser? {
        loadUserCache()
        return userCache[String(uid)]
    }
    private func loadUserCache() {
        guard !userCacheLoaded else { return }
        userCacheLoaded = true
        if let d = try? Data(contentsOf: Self.userCacheURL), let list = try? JSONDecoder().decode([DYIMUser].self, from: d) {
            for u in list { userCache[u.uid] = u }
        }
    }
    private func saveUserCache() {
        if let d = try? JSONEncoder().encode(Array(userCache.values)) { try? d.write(to: Self.userCacheURL, options: .atomic) }
    }

    /// 批量补头像昵称：先查缓存（按 uid），缺的走网页版 im/user/info（同官方私信页：按 sec_uid 批量，原生签名直连）
    /// people: (uid, sec_uid)；返回 uid → 用户
    func users(_ people: [(uid: UInt64, sec: String)], bridge: DouyinBridge, refresh: Bool = false) async -> [String: DYIMUser] {
        loadUserCache()
        var secOf: [String: String] = [:]
        for p in people where p.uid > 0 && !p.sec.isEmpty { secOf[String(p.uid)] = p.sec }
        // 缺资料、或旧缓存里没有关注关系的都重查（关注关系每次启动重查一次）
        let missing = secOf.filter { refresh || userCache[$0.key]?.follow == nil || !followFresh.contains($0.key) }.map(\.value)
        var changed = false
        for chunk in stride(from: 0, to: missing.count, by: 20).map({ Array(missing[$0..<min($0 + 20, missing.count)]) }) {
            do {
                let got = try await bridge.imUserInfo(secs: chunk)
                for u in got {
                    let uid = u.uid.isEmpty ? secOf.first(where: { $0.value == u.sec })?.key ?? "" : u.uid
                    guard !uid.isEmpty else { continue }
                    userCache[uid] = DYIMUser(uid: uid, sec: u.sec, name: u.name, avatar: u.avatar, follow: u.follow, follower: u.follower)
                    if u.follow != nil { followFresh.insert(uid) }
                    changed = true
                }
                DYLiveModel.log("DDNATIVEIM users want=\(chunk.count) got=\(got.count) follow=\(got.filter { $0.follow != nil }.count) followed=\(got.filter { ($0.follow ?? 0) > 0 }.count)")
            } catch { DYLiveModel.log("DDNATIVEIM users fail \(error.localizedDescription)") }
        }
        if changed { saveUserCache() }
        var out: [String: DYIMUser] = [:]
        for p in people { if let u = userCache[String(p.uid)] { out[String(p.uid)] = u } }
        return out
    }

    /// 刷新单个会话（拿最新发送票据）
    private func refresh(_ c: DYIMConversation) async throws -> DYIMConversation {
        let body = try await call(.info, DYPB.field(1, DYPB.field(1, c.id) + DYPB.field(2, c.shortID) + DYPB.field(3, UInt64(c.type))))
        guard let raw = body.data(1), let fresh = Self.conversation(raw), fresh.id == c.id, !fresh.ticket.isEmpty else {
            throw DYIMError.badResponse("会话信息")
        }
        conversations[c.id] = fresh
        return fresh
    }

    /// 发文字。返回服务端消息 id。
    /// - 明确被拒 → .rejected（可重发）
    /// - 请求已发出但回执不完整 / 网络在发送中断 → .unconfirmed（不许自动重发）
    func sendText(_ text: String, to conversationID: String) async throws -> UInt64 {
        try await sendTextReceipt(text, to: conversationID).serverID
    }

    /// 同 `sendText`，但把 client_message_id 一起带出来：自动发送要靠它区分「我这条」和「今天早些时候同文的另一条」。
    /// clientID 由调用方给时：界面先用它画「发送中」气泡，服务端回来的同一条按它对上，不闪不跳。
    func sendTextReceipt(_ text: String, to conversationID: String,
                         baseline: DYIMMessageBaseline = .empty, clientID: String? = nil) async throws -> DYIMSendResult {
        let content = try JSONSerialization.data(withJSONObject: ["aweType": 700, "type": 0, "richTextInfos": [] as [Any], "text": text],
                                                 options: [.sortedKeys, .withoutEscapingSlashes])
        return try await sendContent(content, msgType: 7, text: text, to: conversationID, baseline: baseline, clientID: clientID)
    }

    /// 原生发视频卡片（aweType 800 / 消息类型 8）。字段照网页版官方转发发出的卡片：
    /// itemId、uid（作者）、cover_url / content_thumb（{uri,url_list}）、content_title、cover_width / cover_height
    func sendVideoCardReceipt(_ card: [String: Any], to conversationID: String) async throws -> DYIMSendResult {
        var card = card
        card["aweType"] = 800
        let content = try JSONSerialization.data(withJSONObject: card, options: [.sortedKeys, .withoutEscapingSlashes])
        return try await sendContent(content, msgType: 8, text: "", to: conversationID, baseline: .empty)
    }

    /// 原生发私信总闸：关。发送会被风控随机 KICK 并作废登录，私信一律从网页输入框 / 分享框发
    static let directSendAllowed = false

    private func sendContent(_ content: Data, msgType: UInt64, text: String, to conversationID: String,
                             baseline: DYIMMessageBaseline, clientID preset: String? = nil) async throws -> DYIMSendResult {
        guard Self.directSendAllowed else {
            DYLiveModel.log("DDNATIVEIM send blocked direct-send-off")
            throw DYIMError.rejected("原生发私信已关闭")
        }
        guard var c = try await conversation(conversationID) else { throw DYIMError.badResponse("找不到会话") }
        let t0 = Date()
        // 每次发送前都刷新会话拿最新发送票据（缓存票据会过期，过期时服务端回 status=1）；
        // 身份安全令牌拿不到就不发（缺它直发会被当异常会话、作废登录）。两件互不依赖，并行取。
        async let freshTask = refresh(c)
        async let identityTask = identityTokenViaPage()
        let freshResult: Result<DYIMConversation, Error>
        do { freshResult = .success(try await freshTask) } catch { freshResult = .failure(error) }
        let identityResult: Result<(token: String, deviceID: String), Error>
        do { identityResult = .success(try await identityTask) } catch { identityResult = .failure(error) }
        switch freshResult {
        case .success(let fresh): c = fresh
        case .failure(let error):
            DYLiveModel.log("DDNATIVEIM refresh fail \(error)")
            throw DYIMError.rejected("会话信息刷新失败")
        }
        let identity: (token: String, deviceID: String)
        switch identityResult {
        case .success(let v): identity = v
        case .failure(let error):
            DYLiveModel.log("DDNATIVEIM identity fail \(error)")
            throw DYIMError.rejected("身份令牌获取失败")
        }
        DYLiveModel.log("DDNATIVEIM send prep ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
        let clientID = preset ?? UUID().uuidString.lowercased()
        let sentAt = UInt64(Date().timeIntervalSince1970 * 1000)
        let stime = String(format: "%.1f", Date().timeIntervalSince1970 * 1000)
        func ext(_ k: String, _ v: String) -> Data { DYPB.field(5, DYPB.field(1, k) + DYPB.field(2, v)) }
        var msg = DYPB.field(1, c.id) + DYPB.field(2, UInt64(c.type)) + DYPB.field(3, c.shortID) + DYPB.field(4, content)
        msg += ext("a:chat_bubble", #"{"bubble_id":"-1","bubble_source":"0"}"#) + ext("s:mentioned_users", "")
        msg += ext("s:client_message_id", clientID) + ext("s:stime", stime)
        msg += DYPB.field(6, msgType) + DYPB.field(7, c.ticket) + DYPB.field(8, clientID)
        let body: DYPB.Fields
        do {
            body = try await sendViaPage(.send, msg, identity: identity)
        } catch let e as DYIMError {
            DYLiveModel.log("DDNATIVEIM send fail \(e)")
            if case .badResponse = e {
                if let found = await readBack(c, text: text, clientID: clientID, since: sentAt, baseline: baseline) {
                    DYLiveModel.log("DDNATIVEIM send confirmed-by-readback after=badResponse")
                    return DYIMSendResult(serverID: found, clientID: clientID, sentAt: sentAt)
                }
                throw DYIMError.unconfirmed
            }
            throw e
        } catch {
            // 网络在发送过程中断：服务器可能已经收到
            DYLiveModel.log("DDNATIVEIM send net-error \((error as NSError).code)")
            if let found = await readBack(c, text: text, clientID: clientID, since: sentAt, baseline: baseline) {
                return DYIMSendResult(serverID: found, clientID: clientID, sentAt: sentAt)
            }
            throw DYIMError.unconfirmed
        }
        DYLiveModel.log("DDNATIVEIM send-ack shape=\(body.keys.sorted().map(String.init).joined(separator: ","))")
        let serverID = body.int(1) ?? 0
        let echoed = body.string(4) ?? ""
        let status = body.int(3) ?? 0, extra = body.int(5) ?? 0
        DYLiveModel.log("DDNATIVEIM send server=\(serverID > 0) echo=\(echoed == clientID) status=\(status)/\(extra)")
        if status != 0 || extra != 0 { throw DYIMError.rejected("\(status)/\(extra)") }
        if serverID > 0, echoed == clientID { return DYIMSendResult(serverID: serverID, clientID: clientID, sentAt: sentAt) }
        // 回执不完整：回读聊天记录确认（找我自己在发送之后发的、正文一致的新消息）
        if let found = await readBack(c, text: text, clientID: clientID, since: sentAt, baseline: baseline) {
            DYLiveModel.log("DDNATIVEIM send confirmed-by-readback")
            return DYIMSendResult(serverID: found, clientID: clientID, sentAt: sentAt)
        }
        throw DYIMError.unconfirmed
    }

    /// 发出后核对「对方是否看得到」：
    /// - 按 client_message_id 精确找（正文相同不算，免得把今天早些时候那条当成这次的成功）
    /// - status=1（服务端禁用）、peer 不在 s:visible 名单里 → held，不能报成功
    func deliveryState(_ c: DYIMConversation, clientID: String, text: String, since: UInt64,
                       baseline: DYIMMessageBaseline = .empty, attempts: Int = 3, intervalMS: UInt64 = 800) async -> DYIMDelivery {
        var sawHeld = false
        var lastSeen = "rows=-"
        for attempt in 0..<max(1, attempts) {
            if attempt > 0 { try? await Task.sleep(nanoseconds: max(200, intervalMS) * 1_000_000) }
            let rows: [DYIMMessage]
            do {
                rows = try await recentMessages(c, limit: 30)
            } catch let imErr as DYIMError where imErr.isAuthFatal {
                DYLiveModel.log("DDNATIVEIM delivery abort auth-fatal \(imErr.localizedDescription)")
                return .missing
            } catch {
                continue
            }
            lastSeen = "rows=\(rows.count) mineNew=\(rows.filter { $0.sender == selfUID && !baseline.serverIDs.contains($0.serverID) }.count)"
            let mine = rows.filter { $0.sender == selfUID && selfUID > 0 && !baseline.serverIDs.contains($0.serverID) }
            let fresh = mine.filter { $0.createdMS + 1500 >= since && !baseline.clientIDs.contains($0.clientID) && !$0.isSystem }
            // 网页输入框代发时文字可能被网页改写（表情转成 [火] 之类），按文字对不上；
            // 发送前后只多出**唯一一条**我方新消息时，就认它（基线已排除发送前就有的）
            let hit = mine.first { $0.clientID == clientID && !clientID.isEmpty }
                ?? fresh.filter { $0.text == text }.max(by: { $0.createdMS < $1.createdMS })
                ?? (fresh.count == 1 ? fresh.first : nil)
            guard let m = hit else { continue }
            // 服务端只回了 id、消息体还查不到：先按「未确认」继续等
            guard m.serverID > 0 else { sawHeld = true; continue }
            // 任何非 0 status 都不是正常消息（1 = 服务端禁用/审核中）
            guard m.status == 0 else {
                sawHeld = true
                DYLiveModel.log("DDNATIVEIM delivery held status=\(m.status) server=\(m.serverID > 0)")
                continue
            }
            // 群聊没有单个 peer：服务端 status=0 就表示进了群消息流，所有群成员可见。
            if c.type == 2 {
                DYLiveModel.log("DDNATIVEIM delivery group server=\(m.serverID) status=0")
                return .delivered
            }
            // 对方 uid 解析不出来时不许兜底报成功（2.2.0 的 `if peer > 0` 就是这样放过假成功的）：
            // 宁可判「未确认」交给退避重试，也不在本地先标成功。
            let peer = c.peerUID > 0 ? c.peerUID : peer(of: c.id)
            guard peer > 0 else {
                sawHeld = true
                DYLiveModel.log("DDNATIVEIM delivery unconfirmed no-peer conv=\(c.id.suffix(6)) server=\(m.serverID > 0)")
                continue
            }
            if !m.visible(to: peer) {
                sawHeld = true
                DYLiveModel.log("DDNATIVEIM delivery held invisible-to-peer visible=\(m.ext["s:visible"] ?? "-") invisible=\(m.ext["s:invisible"] ?? "-")")
                continue
            }
            // 留证据：真机导出的诊断里能直接看到回读到的 s:visible 名单
            DYLiveModel.log("DDNATIVEIM delivery delivered server=\(m.serverID) peer=\(peer) visible=\(m.ext["s:visible"] ?? "-") status=0")
            return .delivered
        }
        if !sawHeld { DYLiveModel.log("DDNATIVEIM delivery missing conv=\(c.id.suffix(6)) \(lastSeen)") }
        return sawHeld ? .held : .missing
    }

    /// 删除会话（官方私信页 MarkConversationDelete：cmd 603 / v1/conversation/delete，
    /// DeleteConversationRequestBody：1 id / 2 short_id / 3 type / 4 last_message_index / 6 badge_count）。
    /// 不再靠隐藏网页里模拟右键菜单——会话列表走原生后，网页虚拟列表里常常没有那一行，菜单点不到。
    /// 服务端明确答复 status=0 才算删掉；先不带身份令牌，被拒再带令牌重试一次。
    func deleteConversation(_ conversationID: String) async throws {
        guard let c = try await conversation(conversationID) else { throw DYIMError.badResponse("找不到会话") }
        let payload = DYPB.field(1, c.id) + DYPB.field(2, c.shortID) + DYPB.field(3, UInt64(c.type))
            + DYPB.field(4, c.last?.index ?? 0) + DYPB.field(6, UInt64(max(0, c.badge)))
        do {
            _ = try await sendViaPage(.deleteConversation, payload, identity: nil)
        } catch DYIMError.rejected(let why) {
            DYLiveModel.log("DDNATIVEIM delete reject=\(why) retry-with-identity")
            let identity = try await identityTokenViaPage()
            _ = try await sendViaPage(.deleteConversation, payload, identity: identity)
        }
        conversations.removeValue(forKey: c.id)
    }

    /// 写命令经网页 SDK 签名发出；被拒再带身份令牌重试一次（同删除会话）
    private func writeViaPage(_ cmd: Cmd, _ payload: Data) async throws -> DYPB.Fields {
        do {
            return try await sendViaPage(cmd, payload, identity: nil)
        } catch DYIMError.rejected(let why) {
            DYLiveModel.log("DDNATIVEIM cmd=\(cmd.rawValue) reject=\(why) retry-with-identity")
            let identity = try await identityTokenViaPage()
            return try await sendViaPage(cmd, payload, identity: identity)
        }
    }

    /// 刷新会话设置（置顶 / 免打扰 / 角标），保留列表同步带来的最后一条消息
    func freshConversation(_ id: String) async throws -> DYIMConversation {
        guard let c = try await conversation(id) else { throw DYIMError.badResponse("找不到会话") }
        var fresh = try await refresh(c)
        if fresh.last == nil { fresh.last = c.last }
        if fresh.participants.isEmpty { fresh.participants = c.participants }
        fresh.peerUID = c.peerUID; fresh.peerSec = c.peerSec
        conversations[c.id] = fresh
        return fresh
    }

    /// 置顶 / 免打扰（官方 SetConversationSettingHandler：cmd 921 / v1/conversation/set_setting_info，
    /// SetConversationSettingInfoRequestBody：1 id / 2 short_id / 3 type / 4 set_stick_on_top / 5 set_mute）
    func setConversationSetting(_ id: String, pin: Bool? = nil, mute: Bool? = nil) async throws {
        guard let c = try await conversation(id) else { throw DYIMError.badResponse("找不到会话") }
        var payload = DYPB.field(1, c.id) + DYPB.field(2, c.shortID) + DYPB.field(3, UInt64(c.type))
        if let pin { payload += DYPB.field(4, pin ? 1 : 0) }
        if let mute { payload += DYPB.field(5, mute ? 1 : 0) }
        _ = try await writeViaPage(.setSetting, payload)
        if let pin { conversations[c.id]?.pinned = pin }
        if let mute { conversations[c.id]?.muted = mute }
        DYLiveModel.log("DDNATIVEIM setting ok pin=\(pin.map { $0 ? 1 : 0 } ?? -1) mute=\(mute.map { $0 ? 1 : 0 } ?? -1)")
    }

    /// 已读上报（官方 MarkConversationReadHandler：cmd 2002 / v3/conversation/mark_read，请求体 mark_conversation_read_body）。
    /// 1 id / 2 short_id / 3 type / 4 read_message_index / 5 conv_unread_count / 7 read_message_index_v2 /
    /// 8 read_badge_count / 9 ticket / 10 server_message_id
    func markRead(_ id: String, last seen: DYIMMessage?) async throws {
        let c = try await freshConversation(id)
        let last = [seen, c.last].compactMap { $0 }.filter { $0.serverID > 0 }.max { $0.index < $1.index }
        guard let last, last.index > 0 else { throw DYIMError.badResponse("没有可上报的消息") }
        var payload = DYPB.field(1, c.id) + DYPB.field(2, c.shortID) + DYPB.field(3, UInt64(c.type))
        payload += DYPB.field(4, last.index) + DYPB.field(5, 0)
        if last.indexV2 > 0 { payload += DYPB.field(7, last.indexV2) }
        payload += DYPB.field(8, UInt64(max(0, c.badge))) + DYPB.field(9, c.ticket) + DYPB.field(10, last.serverID)
        _ = try await sendViaPage(.markRead, payload, identity: nil)
        conversations[c.id]?.readBadge = c.badge
        DYLiveModel.log("DDNATIVEIM mark-read ok badge=\(c.badge)")
    }

    /// 删除一条消息（只从自己这边删，官方 sendDeleteMsgRequest：cmd 701 / v1/message/delete，
    /// DeleteMessageRequestBody：1 id / 2 short_id / 3 type / 4 message_id）
    func deleteMessage(_ id: String, serverID: UInt64) async throws {
        guard serverID > 0, let c = try await conversation(id) else { throw DYIMError.badResponse("找不到会话") }
        let payload = DYPB.field(1, c.id) + DYPB.field(2, c.shortID) + DYPB.field(3, UInt64(c.type)) + DYPB.field(4, serverID)
        _ = try await writeViaPage(.deleteMessage, payload)
        DYLiveModel.log("DDNATIVEIM delete-msg ok")
    }

    /// 陌生人会话列表（只读，cmd 1001 / v1/stranger/get_conversation_list，请求体字段 1000：1 cursor / 2 count / 3 show_total_unread；
    /// 回应：1 next_cursor / 2 has_more / 3 total_unread / 4 StrangerConversation[1 short_id / 2 unread / 3 last_message / 4 id / 5 participants]）
    /// 服务端计数转 Int：负数（-1 = 未知）当 0，过大夹到 99_999，不触发越界崩溃
    nonisolated static func count(_ v: UInt64) -> Int {
        let n = Int(truncatingIfNeeded: v)
        return n < 0 ? 0 : min(n, 99_999)
    }

    func strangerConversations(maxPages: Int = 3) async throws -> (items: [DYIMStranger], total: Int) {
        var out: [DYIMStranger] = []
        var cursor: UInt64 = 0
        var total = 0
        for page in 0..<maxPages {
            let body: DYPB.Fields
            do { body = try await call(.strangerList, DYPB.field(1, cursor) + DYPB.field(2, 50) + DYPB.field(3, 1)) }
            catch {
                // 翻页紧跟着第一页常被回 409 限流：已经拿到的先用，不整张表退回网页
                guard page > 0 else { throw error }
                DYLiveModel.log("DDNATIVEIM stranger page=\(page) fail \(error) keep=\(out.count)")
                break
            }
            // 翻页的回应里总未读可能是 -1（varint 解成 UInt64.max），Int(_:) 遇到越界会直接崩，一律按截断转再夹住
            if let t = body.int(3) { total = Self.count(t) }
            for v in body[4] ?? [] {
                guard let f = v.data.flatMap(DYPB.decode), let id = f.string(4), !id.isEmpty else { continue }
                var s = DYIMStranger(id: id, shortID: f.int(1) ?? 0, unread: Self.count(f.int(2) ?? 0))
                s.last = f.data(3).flatMap(Self.message)
                let people = (f[5] ?? []).compactMap { p -> (UInt64, String)? in
                    guard let pf = p.data.flatMap(DYPB.decode), let uid = pf.int(1) else { return nil }
                    return (uid, pf.string(5) ?? "")
                }
                let other = people.first { $0.0 != selfUID } ?? (peer(of: id), "")
                s.peerUID = other.0
                s.peerSec = other.1.isEmpty ? (s.last.flatMap { $0.sender == other.0 ? $0.secSender : nil } ?? "") : other.1
                out.append(s)
            }
            guard (body.int(2) ?? 0) != 0, let next = body.int(1), next != cursor else { break }
            cursor = next
        }
        DYLiveModel.log("DDNATIVEIM stranger n=\(out.count) total=\(total)")
        return (out, total)
    }

    /// 发送后回读：最多 3 次、间隔 0.8 秒。
    /// 先按 client_message_id 精确匹配；服务端没回这个 ext 时再退回「同文 + 时间窗」，
    /// 并且一律排除：发送前就存在的消息（基线）、任何非 0 status（审核中/禁用）、没有服务端 id 的消息。
    private func readBack(_ c: DYIMConversation, text: String, clientID: String, since: UInt64,
                          baseline: DYIMMessageBaseline) async -> UInt64? {
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 800_000_000) }
            guard let rows = try? await recentMessages(c, limit: 30) else { continue }
            let mine = rows.filter {
                $0.sender == selfUID && selfUID > 0 && $0.status == 0 && $0.serverID > 0
                    && !baseline.serverIDs.contains($0.serverID)
            }
            if let m = mine.first(where: { $0.clientID == clientID && !clientID.isEmpty }) {
                return m.serverID
            }
            if let m = mine.filter({ $0.text == text && $0.createdMS + 1500 >= since && !baseline.clientIDs.contains($0.clientID) })
                .max(by: { $0.createdMS < $1.createdMS }) {
                return m.serverID
            }
        }
        return nil
    }
}


#if DEBUG
/// 私信发送探针：DOUDUO_IMSEND=<文字> → 发给唯一的单聊会话
/// 发完立即检查登录、回读确认。只发一条，不重试。
@MainActor enum DDIMSendProbe {
    static func run(_ text: String) async {
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        do {
            let list = try await DYNativeIM.shared.loadConversations(maxPages: 3)
            let singles = list.filter { $0.type == 1 }
            guard singles.count == 1, let c = singles.first else {
                DYLiveModel.log("DDIMSEND abort singles=\(singles.count)"); return
            }
            DYLiveModel.log("DDIMSEND start conv=\(c.id.suffix(6)) len=\(text.count)")
            let t0 = Date()
            do {
                let sid = try await DYNativeIM.shared.sendText(text, to: c.id)
                DYLiveModel.log("DDIMSEND ok server=\(sid > 0) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            } catch {
                DYLiveModel.log("DDIMSEND fail \(error)")
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let again = try? await DYNativeIM.shared.loadConversations(maxPages: 1)
            let msgs = try? await DYNativeIM.shared.recentMessages(c, limit: 5)
            let mine = msgs?.filter { $0.sender == DYNativeIM.shared.selfUID && $0.text == text }.count ?? -1
            let selfOK = (try? await DouyinBridge.primary?.selfSecUid()) != nil
            DYLiveModel.log("DDIMSEND after reread=\(again?.count ?? -1) found=\(mine) profileSelf=\(selfOK)")
        } catch {
            DYLiveModel.log("DDIMSEND list fail \(error)")
        }
    }
}

/// 私信只读探针：DOUDUO_IMREAD=1 → 拉会话列表 + 第一个会话最近消息，只记条数/字段形状，不记内容，不发任何消息
@MainActor enum DDIMReadProbe {
    static func run() async {
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        let t0 = Date()
        do {
            let list = try await DYNativeIM.shared.loadConversations(maxPages: 3)
            let single = list.filter { $0.type == 1 }.count
            DYLiveModel.log("DDIMREAD convs n=\(list.count) single=\(single) ticket=\(list.filter { !$0.ticket.isEmpty }.count) named=\(list.filter { !$0.name.isEmpty }.count) self=\(DYNativeIM.shared.selfUID > 0) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            // 会话条目结构（只记字段号 / 线型 / 长度）
            if let raw = DYNativeIM.shared.debugLastInitItem {
                DYLiveModel.log("DDIMREAD item shape=\(DYPB.shape(raw))")
                if let f = DYPB.decode(raw) {
                    for k in f.keys.sorted() { if let d = f[k]?.first?.data, d.count > 2 { DYLiveModel.log("DDIMREAD item.\(k) shape=\(DYPB.shape(d).prefix(400))") } }
                    if let head = f.data(1), let h = DYPB.decode(head) {
                        for k in h.keys.sorted() { if let d = h[k]?.first?.data, d.count > 2, DYPB.decode(d) != nil { DYLiveModel.log("DDIMREAD head.\(k) shape=\(DYPB.shape(d).prefix(300))") } }
                    }
                }
            }
            if let bridge = DouyinBridge.primary {
                let users = await DYNativeIM.shared.users(list.map { ($0.peerUID, $0.peerSec) }, bridge: bridge)
                for c in list.prefix(5) {
                    let u = users[String(c.peerUID)]
                    DYLiveModel.log("DDIMREAD row type=\(c.type) peer=\(c.peerUID > 0) sec=\(!c.peerSec.isEmpty) name=\((u?.name ?? c.name).count) avatar=\(!(u?.avatar ?? c.avatar).isEmpty) preview=\(c.last?.preview.count ?? -1) last=\(c.last?.createdMS ?? 0) unread=\(c.unread) pinned=\(c.pinned) muted=\(c.muted)")
                }
            }
            for c in list.prefix(3) {
                let msgs = try await DYNativeIM.shared.recentMessages(c, limit: 20)
                let mine = msgs.filter { $0.sender == DYNativeIM.shared.selfUID }.count
                let texts = msgs.filter { $0.text != nil }.count
                let types = Set(msgs.map(\.type)).sorted().map(String.init).joined(separator: ",")
                DYLiveModel.log("DDIMREAD msgs conv=\(c.id.suffix(6)) type=\(c.type) n=\(msgs.count) mine=\(mine) text=\(texts) types=\(types)")
                let kinds = msgs.map { m -> String in
                    switch m.body { case .text: "t"; case .sticker: "s"; case .image: "i"; case .video: "v"; case .recalled: "r"; case .system: "y"; case .unsupported(let a): "u\(a)" }
                }.joined(separator: ",")
                let page2 = try? await DYNativeIM.shared.messagePage(c, before: msgs.map(\.index).min() ?? 0, limit: 20)
                DYLiveModel.log("DDIMREAD kinds=\(kinds) idx=\(msgs.map(\.index).min() ?? 0)..\(msgs.map(\.index).max() ?? 0) page2=\(page2?.messages.count ?? -1) more=\(page2?.hasMore ?? false)")
            }
            // 身份令牌（只取，不发消息）
            do { let id = try await DYNativeIM.shared.identityToken(force: true); DYLiveModel.log("DDIMREAD identity token=\(id.token.count) did=\(id.deviceID.count)") }
            catch { DYLiveModel.log("DDIMREAD identity fail \(error)") }
            // 取完令牌再读一次，确认没被踢
            let again = try? await DYNativeIM.shared.loadConversations(maxPages: 1)
            let after = await DYNativeCookies.load()
            DYLiveModel.log("DDIMREAD done loggedIn=\(!(after.map["sessionid"] ?? "").isEmpty) reread=\(again?.count ?? -1)")
        } catch {
            DYLiveModel.log("DDIMREAD fail \(error)")
        }
    }
}
#endif


#if DEBUG
enum DDIMNativeCapture {
    static var dry: Bool { ProcessInfo.processInfo.environment["DOUDUO_IMSEND_DRY"] == "1" }
    static func record(_ r: URLRequest, body: Data, seqUsed: Bool) {
        var h: [String: String] = [:]
        for (k, v) in r.allHTTPHeaderFields ?? [:] where k.lowercased() != "cookie" { h[k.lowercased()] = v }
        let ck = (r.value(forHTTPHeaderField: "Cookie") ?? "").split(separator: ";").map { $0.split(separator: "=").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? "" }.sorted()
        let o: [String: Any] = ["kind": "native", "u": r.url?.absoluteString ?? "", "h": h, "body": body.base64EncodedString(), "cookies": ck]
        guard let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) else { return }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ddimcap.jsonl")
        let line = s + "\n"
        if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(Data(line.utf8)); try? fh.close() }
        else { try? Data(line.utf8).write(to: url) }
    }
}
#endif


#if DEBUG
/// DOUDUO_CHATJS=<js 表达式>：私信网页加载后执行并记录结果（只用于找网页 IM SDK 入口）
@MainActor enum DDChatJSProbe {
    static func run(_ js: String) async {
        for _ in 0..<40 {
            if let w = DouyinWeb.chatWeb, w.url?.path.hasPrefix("/chat") == true, !w.isLoading { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        try? await Task.sleep(nanoseconds: 6_000_000_000)
        guard let w = DouyinWeb.chatWeb else { DYLiveModel.log("DDCHATJS no-web"); return }
        do {
            let r = try await w.callAsyncJavaScript(js, arguments: [:], contentWorld: .page)
            let out = String(describing: r ?? "nil")
            var i = out.startIndex
            var n = 0
            while i < out.endIndex, n < 30 {
                let j = out.index(i, offsetBy: 900, limitedBy: out.endIndex) ?? out.endIndex
                DYLiveModel.log("DDCHATJS[\(n)] \(out[i..<j])"); i = j; n += 1
            }
        } catch { DYLiveModel.log("DDCHATJS err \(error)") }
    }
}
#endif

