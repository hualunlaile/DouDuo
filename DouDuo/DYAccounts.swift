import CryptoKit
import Foundation
import Security
import SwiftUI
import UIKit
import WebKit

/// 多账号：每个账号存一份抖音网页的登录 cookie，切换 = 换 cookie + 重载签名页。
/// - cookie 是登录凭据：整份存 Keychain（仅本机、解锁后可读、不进 iCloud 备份），App 文件里只放昵称头像等展示信息
/// - 「退出登录」只清本机登录态（删 cookie），不调抖音的登出接口——调了会让抖音作废这份凭据，存着的账号就切不回来了
/// - 「移除账号」才把存着的凭据一起删掉
struct DYSavedAccount: Codable, Identifiable, Equatable {
    var id: String          // 抖音 uid
    var name: String
    var avatar: String?
    var secUid: String
    var savedAt: Date
}

@MainActor
final class DYAccountStore: ObservableObject {
    static let shared = DYAccountStore()
    @Published private(set) var accounts: [DYSavedAccount] = []
    /// 当前登录的账号 uid（只是记录，真实登录态以 cookie 为准）
    @Published private(set) var currentID: String?

    private static let listKey = "douduo_accounts_v1"
    private static let currentKey = "douduo_account_current_v1"
    private static let pendingKey = "douduo_account_pending_v1"
    private static let pendingAccountID = "__pending__"
    private static let service = "me.rrmm.douduo.accounts"
    /// 自动恢复的冷却时间。抖音真的把凭据作废时别反复灌旧 cookie，越试越像机器人。
    private static let autoRestoreCooldown: TimeInterval = 60 * 60
    private static var lastAutoRestore = Date.distantPast
    private var autoSaveStarted = false
    /// 登录确认完成时刻（用于切后台缓存清理宽限期，避免与 WebKit 落盘竞争）
    private(set) var lastLoginConfirmedAt: Date = .distantPast
    /// 最近一次快照持久化后端：kc=Keychain / fb=沙盒加密文件回退 / err:OSStatus
    private(set) var lastStorageBackend: String = "kc"
    /// 是否存在尚未绑定 uid 的待晋升登录快照（扫码/验证码刚成功即落盘，防杀进程丢会话）
    @Published private(set) var hasPendingSession: Bool = false

    /// 是否存在可恢复的本机登录记录（已绑定账号或待晋升登录快照）
    var hasSavedSessionSnapshot: Bool { currentID != nil || hasPendingSession }

    /// 刚完成登录后的短宽限期（秒），避免切后台立刻清理 WebKit 缓存干扰 Cookie 落盘
    var inPostLoginGraceWindow: Bool { Date().timeIntervalSince(lastLoginConfirmedAt) < 15 }

    /// 认证相关 Cookie 名称：若抖音下发为无过期时间的 session cookie，补齐持久过期时间防杀进程被 WebKit 清掉
    private static let persistentAuthCookieNames: Set<String> = [
        "sessionid", "sessionid_ss", "sid_tt", "sid_guard", "uid_tt", "uid_tt_ss",
        "sid_ucp_v1", "ssid_ucp_v1", "passport_csrf_token", "passport_csrf_token_default",
        "odin_tt", "ttwid", "passport_auth_status", "passport_auth_status_ss"
    ]
    private static let sessionCookieFallbackTTL: TimeInterval = 30 * 24 * 3600

    init() {
        if let d = UserDefaults.standard.data(forKey: Self.listKey),
           let a = try? JSONDecoder().decode([DYSavedAccount].self, from: d) { accounts = a }
        currentID = UserDefaults.standard.string(forKey: Self.currentKey)
        hasPendingSession = UserDefaults.standard.bool(forKey: Self.pendingKey)
    }

    #if DEBUG
    private var seeded = false
    /// UI 测试：DOUDUO_FAKE_ACCOUNTS=1 放两个假账号（假 cookie，只验证切换/退出/移除流程）
    func seedFakeAccountsIfNeeded() {
        guard ProcessInfo.processInfo.environment["DOUDUO_FAKE_ACCOUNTS"] == "1", !seeded else { return }
        seeded = true
        accounts.removeAll { $0.id == "1001" || $0.id == "1002" }   // 每次启动都放回两个干净的假账号
        for (uid, name) in [("1001", "测试账号甲"), ("1002", "测试账号乙")] {
            let c: [[String: Any]] = [["name": "sessionid", "value": "fake-\(uid)", "domain": ".douyin.com", "path": "/",
                                       "secure": true, "httpOnly": true, "expires": Date().addingTimeInterval(86400).timeIntervalSince1970]]
            if let d = try? JSONSerialization.data(withJSONObject: c) { Self.keychainSet(d, account: uid) }
            // 每个假账号一份假的安全 SDK 密钥：切换后看 webRestored 条数 / 签名页 DDKEYS 的 sdkN 是否跟着换
            let extras = DYAccountLoginExtras(webStorage: ["security-sdk/dd_fake_\(uid)": "fake-\(uid)"])
            if let d = try? JSONEncoder().encode(extras) { Self.keychainSet(d, account: Self.extrasAccount(uid)) }
            accounts.append(DYSavedAccount(id: uid, name: name, avatar: nil, secUid: "sec\(uid)", savedAt: Date()))
        }
        persist()
    }
    /// 测试核对：当前 cookie 里的 sessionid
    static func debugSessionValue() async -> String? {
        await douyinCookies().first { $0.name == "sessionid" }?.value
    }
    #endif

    // MARK: 登录后记账号

    private static func isValidCookieValue(_ v: String) -> Bool {
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && t.lowercased() != "deleted" && t.lowercased() != "null"
    }

    private static func hasValidSessionCookie(_ cookies: [HTTPCookie]) -> Bool {
        let now = Date()
        return cookies.contains { c in
            (c.name == "sessionid" || c.name == "sessionid_ss")
                && isValidCookieValue(c.value)
                && (c.expiresDate == nil || c.expiresDate! > now)
        }
    }

    /// 过滤已过期与空墓碑 Cookie，并为无 expiresDate 的核心认证 Session Cookie 补齐持久化过期时间
    static func normalizedForPersistence(_ cookies: [HTTPCookie], now: Date = Date()) -> [HTTPCookie] {
        let fallbackExpiry = now.addingTimeInterval(sessionCookieFallbackTTL)
        return cookies.compactMap { c in
            if let exp = c.expiresDate, exp <= now { return nil }
            guard isValidCookieValue(c.value) else { return nil }
            if c.expiresDate == nil, persistentAuthCookieNames.contains(c.name) {
                var props = c.properties ?? [:]
                props[.expires] = fallbackExpiry
                props.removeValue(forKey: .discard)
                return HTTPCookie(properties: props) ?? c
            }
            return c
        }
    }

    /// 把 WKWebsiteDataStore 中无过期时间的认证 Session Cookie 就地升级为持久 Cookie，确保杀进程后仍可留存
    @discardableResult
    static func upgradeSessionCookiesInWebKit() async -> Int {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let all = await store.allCookies().filter { isDouyin($0.domain) }
        let now = Date()
        let fallbackExpiry = now.addingTimeInterval(sessionCookieFallbackTTL)
        var upgraded = 0
        for c in all where c.expiresDate == nil && persistentAuthCookieNames.contains(c.name) && isValidCookieValue(c.value) {
            var props = c.properties ?? [:]
            props[.expires] = fallbackExpiry
            props.removeValue(forKey: .discard)
            if let persistent = HTTPCookie(properties: props) {
                await store.setCookie(persistent)
                upgraded += 1
            }
        }
        return upgraded
    }

    /// 统一 1 行实证诊断日志（不泄露任何完整凭据，仅输出前 6 位短前缀）
    static func diagLog(stage: String, cause: String, sid: String?, uid: String? = nil, net: String = "NONE") {
        let sidTag = sid.flatMap { $0.isEmpty ? nil : String($0.prefix(6)) } ?? "NONE"
        let uidTag = uid.flatMap { $0.isEmpty ? nil : "…" + String($0.suffix(4)) } ?? "NONE"
        let kcTag = DYAccountStore.shared.lastStorageBackend
        DYLiveModel.log("DDDIAG stage=\(stage) cause=\(cause) sid=\(sidTag) uid=\(uidTag) kc=\(kcTag) net=\(net)")
    }

    func markLoginCompleted() {
        lastLoginConfirmedAt = Date()
    }

    /// 登录成功即刻落盘待绑定快照（必须在登录弹窗 dismiss() / bridge.reload() 之前 await 完成）：
    /// 即使还没拉到 selfProfile() 或用户立刻杀进程，冷启动仍能完整恢复登录 Cookie 与安全 SDK 密钥。
    @discardableResult
    func savePendingLoginSnapshot(from loginWeb: WKWebView?) async -> Bool {
        _ = await Self.upgradeSessionCookiesInWebKit()
        let rawCookies = await Self.douyinCookies()
        let cookies = Self.normalizedForPersistence(rawCookies)
        guard Self.hasValidSessionCookie(cookies), let blob = Self.encode(cookies) else {
            Self.diagLog(stage: "LOGIN_SAVE", cause: "COOKIE_NIL", sid: nil, uid: currentID)
            return false
        }
        let sid = cookies.first { $0.name == "sessionid" }?.value ?? cookies.first { $0.name == "sessionid_ss" }?.value
        let saved = Self.secretSet(blob, account: Self.pendingAccountID)
        await Self.saveExtras(uid: Self.pendingAccountID, cookies: cookies, preferredWeb: loginWeb)
        hasPendingSession = true
        lastLoginConfirmedAt = Date()
        UserDefaults.standard.set(true, forKey: Self.pendingKey)
        UserDefaults.standard.synchronize()
        DYNativeCookies.invalidate()
        Self.diagLog(stage: "LOGIN_SAVE", cause: saved ? "OK_PENDING" : "KC_FAIL", sid: sid, uid: currentID)
        DYLiveModel.log("DDACCOUNT pending-saved cookies=\(cookies.count) backend=\(lastStorageBackend)")
        return saved
    }

    /// 当前登录的人：把这份登录 cookie 存起来（同一个 uid 覆盖），并把待绑定快照里的安全 SDK 密钥合并晋升
    func remember(_ user: DYUser) async {
        guard !user.uid.isEmpty else { return }
        _ = await Self.upgradeSessionCookiesInWebKit()
        let cookies = Self.normalizedForPersistence(await Self.douyinCookies())
        guard Self.hasValidSessionCookie(cookies) else { return }
        guard let blob = Self.encode(cookies) else { return }
        _ = Self.secretSet(blob, account: user.uid)
        await Self.saveExtras(uid: user.uid, cookies: cookies, mergingPending: hasPendingSession)
        if hasPendingSession {
            Self.forget(Self.pendingAccountID)
            hasPendingSession = false
            UserDefaults.standard.set(false, forKey: Self.pendingKey)
        }
        let entry = DYSavedAccount(id: user.uid, name: user.name, avatar: user.avatar, secUid: user.secUid, savedAt: Date())
        if let i = accounts.firstIndex(where: { $0.id == user.uid }) { accounts[i] = entry } else { accounts.append(entry) }
        currentID = user.uid
        persist()
        DYNativeCookies.invalidate()
        DYStreakKeeper.shared.notifyAuthReady()
        let sid = cookies.first { $0.name == "sessionid" }?.value ?? cookies.first { $0.name == "sessionid_ss" }?.value
        Self.diagLog(stage: "LOGIN_SAVE", cause: "OK_BOUND", sid: sid, uid: user.uid)
        DYLiveModel.log("DDACCOUNT remember uid=…\(user.uid.suffix(4)) n=\(accounts.count) cookies=\(cookies.count) backend=\(lastStorageBackend)")
    }

    // MARK: 切换 / 退出 / 移除

    /// 切到存着的账号：整份登录快照换回去——cookie、网页安全 SDK 的密钥、原生扫码登录的 cookie 罐 / 票据 / 私钥。
    /// 只换 cookie 不够：登录绑着设备密钥，对不上的话写操作失败、严重时抖音直接作废登录（见 DYAccountLoginExtras）。
    func switchTo(_ account: DYSavedAccount) async -> Bool {
        guard let blob = Self.secretGet(account: account.id), let rawCookies = Self.decode(blob), !rawCookies.isEmpty else {
            DYLiveModel.log("DDACCOUNT switch missing uid=…\(account.id.suffix(4))")
            return false
        }
        let cookies = Self.normalizedForPersistence(rawCookies)
        // 先把当前账号的最新快照存一下（抖音会续期 cookie / 票据，别拿旧的覆盖）
        await refreshCurrentSnapshot()
        let extras = Self.loadExtras(account.id)
        await Self.clearDouyinSession()
        Self.clearNativeLogin()
        let store = WKWebsiteDataStore.default().httpCookieStore
        for c in cookies { await store.setCookie(c) }
        if extras.hasNativeLogin { Self.importNativeLogin(extras) }
        let restored = await Self.restoreWebStorage(extras.webStorage)
        currentID = account.id
        if hasPendingSession {
            Self.forget(Self.pendingAccountID)
            hasPendingSession = false
            UserDefaults.standard.set(false, forKey: Self.pendingKey)
        }
        persist()
        Self.clearAccountCaches()
        DYLiveModel.log("DDACCOUNT switch uid=…\(account.id.suffix(4)) cookies=\(cookies.count) \(extras.logSummary) webRestored=\(restored.map(String.init) ?? "fail")")
        #if DEBUG
        DYLiveModel.log("DDACCOUNT now sessionid=\(await Self.debugSessionValue() ?? "none")")
        #endif
        return true
    }

    /// 退出登录。
    /// - forget = true（「退出当前账号」）：连同本机存的登录信息、消息缓存一起删掉，账号从列表移除
    /// - forget = false（添加账号 / 重新登录前）：只清本机登录态，账号留在列表里可以切回来
    func signOut(forget: Bool = false) async {
        let leaving = currentID
        let scope = DYMessageCache.scope(of: await Self.douyinCookies())
        if !forget { await refreshCurrentSnapshot() }
        await Self.clearDouyinSession()
        // 原生扫码登录那一份也要清：不清的话原生请求仍按上一个账号发
        Self.clearNativeLogin()
        currentID = nil
        if hasPendingSession {
            Self.forget(Self.pendingAccountID)
            hasPendingSession = false
            UserDefaults.standard.set(false, forKey: Self.pendingKey)
        }
        if forget {
            if let id = leaving { Self.forget(id) }
            accounts.removeAll { $0.id == leaving }
            DYMessageCache.purge(scope: scope)
        }
        persist()
        Self.clearAccountCaches()
        DYLiveModel.log("DDACCOUNT sign-out forget=\(forget) n=\(accounts.count)")
        #if DEBUG
        DYLiveModel.log("DDACCOUNT now sessionid=\(await Self.debugSessionValue() ?? "none")")
        #endif
    }

    /// 从列表里移除（连同存着的登录凭据和这个账号的消息缓存）
    func remove(_ account: DYSavedAccount) {
        if let blob = Self.secretGet(account: account.id, quiet: true), let cookies = Self.decode(blob) {
            DYMessageCache.purge(scope: DYMessageCache.scope(of: cookies))
        }
        Self.forget(account.id)
        accounts.removeAll { $0.id == account.id }
        persist()
        DYLiveModel.log("DDACCOUNT remove uid=…\(account.id.suffix(4)) n=\(accounts.count)")
    }

    private static func forget(_ id: String) {
        keychainDelete(account: id)
        keychainDelete(account: extrasAccount(id))
        fallbackDelete(account: id)
        fallbackDelete(account: extrasAccount(id))
    }

    /// 当前账号的 cookie 刷新一份进 Keychain（只有当前 sessionid 非空且未过期才覆写，防止掉线态冲掉有效备份）
    private func refreshCurrentSnapshot() async {
        let targetID: String?
        if let id = currentID, accounts.contains(where: { $0.id == id }) {
            targetID = id
        } else if hasPendingSession {
            targetID = Self.pendingAccountID
        } else {
            targetID = nil
        }
        guard let id = targetID else { return }
        _ = await Self.upgradeSessionCookiesInWebKit()
        let cookies = Self.normalizedForPersistence(await Self.douyinCookies())
        guard Self.hasValidSessionCookie(cookies), let blob = Self.encode(cookies) else { return }
        _ = Self.secretSet(blob, account: id)
        await Self.saveExtras(uid: id, cookies: cookies)
    }

    /// 保活快照：抖音会续期 cookie，快照只在登录/切换时存一次的话很快就是旧的，
    /// 真掉登录时拿旧凭据去恢复只会失败。前台每 5 分钟刷新一份，后台不做事。
    func startAutoSaveIfNeeded() {
        guard !autoSaveStarted else { return }
        autoSaveStarted = true
        Task { @MainActor [weak self] in
            while let self {
                if UIApplication.shared.applicationState == .active { await self.refreshCurrentSnapshot() }
                try? await Task.sleep(for: .seconds(5 * 60))
            }
        }
    }

    /// 登录被清掉时的一次自愈：用本机存的那份快照把 cookie / 安全 SDK 密钥 / 原生票据写回去。
    /// 支持已绑定账号快照，也支持登录刚完成尚未拿到 uid 的待晋升快照；冷却防反复拉扯。
    func restoreCurrentIfPossible(fromLaunch: Bool = false) async -> Bool {
        let targetID: String?
        if let id = currentID, accounts.contains(where: { $0.id == id }) {
            targetID = id
        } else if hasPendingSession {
            targetID = Self.pendingAccountID
        } else {
            targetID = nil
        }
        guard let id = targetID,
              let blob = Self.secretGet(account: id),
              let rawCookies = Self.decode(blob),
              Self.hasValidSessionCookie(rawCookies) else {
            Self.diagLog(stage: fromLaunch ? "LAUNCH_BOOT" : "COOKIE_OBS",
                         cause: targetID == nil ? "NO_SNAP" : "KC_FAIL",
                         sid: nil, uid: currentID)
            DYLiveModel.log("DDACCOUNT auto-restore skip: no saved snapshot target=\(targetID ?? "nil")")
            return false
        }
        let now = Date()
        if !fromLaunch, now.timeIntervalSince(Self.lastAutoRestore) < Self.autoRestoreCooldown {
            DYLiveModel.log("DDACCOUNT auto-restore skip: cooldown")
            return false
        }
        Self.lastAutoRestore = now
        let cookies = Self.normalizedForPersistence(rawCookies, now: now)
        DYSessionWatch.shared.suppressed += 1
        defer { Task { @MainActor in try? await Task.sleep(for: .seconds(2)); DYSessionWatch.shared.suppressed -= 1 } }
        let store = WKWebsiteDataStore.default().httpCookieStore
        for c in cookies { await store.setCookie(c) }
        let extras = Self.loadExtras(id)
        if extras.hasNativeLogin { Self.importNativeLogin(extras) }
        _ = await Self.restoreWebStorage(extras.webStorage)
        let value = await DYLoginState.sessionValue()
        Self.diagLog(stage: fromLaunch ? "LAUNCH_BOOT" : "COOKIE_OBS",
                     cause: value == nil ? "RESTORE_FAIL" : (id == Self.pendingAccountID ? "RESTORED_PENDING" : "RESTORED"),
                     sid: value, uid: id == Self.pendingAccountID ? nil : id)
        DYLiveModel.log("DDACCOUNT auto-restore target=\(id == Self.pendingAccountID ? "pending" : "…" + String(id.suffix(4))) \(extras.logSummary) backend=\(lastStorageBackend) session=\(value == nil ? "fail" : "ok")")
        return value != nil
    }

    // MARK: 设备密钥快照（见 DYAccountLoginExtras）

    static func extrasAccount(_ uid: String) -> String { uid + "#extras" }

    private static func loadExtras(_ uid: String) -> DYAccountLoginExtras {
        secretGet(account: extrasAccount(uid), quiet: true)
            .flatMap { try? JSONDecoder().decode(DYAccountLoginExtras.self, from: $0) } ?? DYAccountLoginExtras()
    }

    /// 读当前这份：优先从刚刚完成登录的网页（preferredWeb）或签名页读安全 SDK 密钥
    private static func captureExtras(cookies: [HTTPCookie], preferredWeb: WKWebView? = nil) async -> DYAccountLoginExtras {
        var out = DYAccountLoginExtras()
        let candidates = [preferredWeb, DouyinBridge.primary?.web].compactMap { $0 }
        for web in candidates where web.url?.host == "www.douyin.com" {
            if let raw = try? await web.callAsyncJavaScript(DYWebStorageScript.read, contentWorld: .page) as? [String: Any] {
                let filtered = DYAccountLoginExtras.filterWebStorage(raw)
                if !filtered.isEmpty { out.webStorage = filtered; break }
            }
        }
        let session = cookies.first { $0.name == "sessionid" }?.value ?? cookies.first { $0.name == "sessionid_ss" }?.value
        if let st = DYNativeTicket.exportState(), let jarSession = DYCookieJar.shared.value("sessionid"), jarSession == session {
            out.nativeJar = DYCookieJar.shared.cookies
            out.nativeTicket = st.ticket
            out.nativeKey = st.key
        }
        return out
    }

    private static func saveExtras(uid: String, cookies: [HTTPCookie], preferredWeb: WKWebView? = nil, mergingPending: Bool = false) async {
        var base = loadExtras(uid)
        if mergingPending { base = base.merging(newer: loadExtras(pendingAccountID)) }
        let merged = base.merging(newer: await captureExtras(cookies: cookies, preferredWeb: preferredWeb))
        guard let d = try? JSONEncoder().encode(merged) else { return }
        _ = secretSet(d, account: extrasAccount(uid))
        DYLiveModel.log("DDACCOUNT extras saved target=\(uid == pendingAccountID ? "pending" : "…" + String(uid.suffix(4))) \(merged.logSummary)")
    }

    /// 原生扫码登录的那一份（cookie 罐 + 票据 + 私钥）：全局只有一份，换账号时必须清掉或换成那个账号的
    private static func clearNativeLogin() {
        DYCookieJar.dropNativeSession(reason: "account-change")
        DYNativeIM.shared.resetForAccountChange()
    }

    private static func importNativeLogin(_ e: DYAccountLoginExtras) {
        guard let jar = e.nativeJar, let ticket = e.nativeTicket, let key = e.nativeKey else { return }
        DYCookieJar.shared.replaceAll(jar)
        DYNativeTicket.importState(ticket: ticket, key: key)
        DYNativeCookies.invalidate()
        DYTicketStore.invalidate()
    }

    /// 把那个账号的安全 SDK 密钥写回 www.douyin.com 的 localStorage。
    /// 用一个不联网、不跑抖音脚本的临时网页（空白页 + www.douyin.com 源）写，免得抖音的 SDK 在写的同时又生成一把新的。
    /// 返回写入后的条数；没有要写的返回 0，写失败返回 nil。
    private static func restoreWebStorage(_ entries: [String: String]) async -> Int? {
        guard !entries.isEmpty else { return 0 }
        let writer = DYWebStorageWriter()
        return await writer.write(entries)
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(accounts) { UserDefaults.standard.set(d, forKey: Self.listKey) }
        UserDefaults.standard.set(currentID, forKey: Self.currentKey)
        UserDefaults.standard.set(hasPendingSession, forKey: Self.pendingKey)
        UserDefaults.standard.synchronize()
    }

    // MARK: cookie

    static func douyinCookies() async -> [HTTPCookie] {
        await WKWebsiteDataStore.default().httpCookieStore.allCookies().filter { isDouyin($0.domain) }
    }

    private static func isDouyin(_ domain: String) -> Bool {
        let d = domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return ["douyin.com", "iesdouyin.com", "amemv.com", "snssdk.com"].contains { d == $0 || d.hasSuffix("." + $0) }
    }

    /// 删掉抖音相关 cookie（登录态）。localStorage 等网站数据也一起清，免得上一个账号的页面状态串过来
    static func clearDouyinSession() async {
        // App 自己清的（退出 / 切换）：登录守护不弹「登录已失效」；cookie 变化通知是异步到的，多留 2 秒
        DYSessionWatch.shared.suppressed += 1
        defer { Task { @MainActor in try? await Task.sleep(for: .seconds(2)); DYSessionWatch.shared.suppressed -= 1 } }
        // 原生登录的会话不在网页存储里，单删网页 cookie 清不掉它：切换 / 退出后还会拿旧票据签名
        DYCookieJar.dropNativeSession(reason: "clear-session")
        let store = WKWebsiteDataStore.default()
        for c in await store.httpCookieStore.allCookies() where isDouyin(c.domain) {
            await store.httpCookieStore.deleteCookie(c)
        }
        let types: Set<String> = [WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage, WKWebsiteDataTypeIndexedDBDatabases]
        let records = await store.dataRecords(ofTypes: types).filter { isDouyin($0.displayName) }
        await store.removeData(ofTypes: types, for: records)
    }

    /// 换账号时清掉跟账号绑定的本地画面缓存（消息/联系人缓存按 uid 分目录，会自己换）
    static func clearAccountCaches() {
        DYChatSnapshotCache.shared.clearAll()
        sessionDidChange()
    }

    /// 登录态变了（App 内登录成功 / 切换 / 退出）：立刻重新核对账号。
    /// 信息页的账号核对有 5 分钟缓存，以前登录后还拿着「未登录时打开的聊天网页」，信息一直加载不出来。
    /// prepare() 发现账号变了会丢掉旧聊天网页，后台下一轮按新账号重开 /chat。
    static func sessionDidChange() {
        DYMessageCache.shared.invalidateScope()
        Task { @MainActor in
            await DYMessageCache.shared.prepare()
            DYLiveModel.log("DDACCOUNT session changed → message scope rechecked")
        }
    }

    private static func encode(_ cookies: [HTTPCookie]) -> Data? {
        let arr: [[String: Any]] = cookies.map { c in
            var p: [String: Any] = ["name": c.name, "value": c.value, "domain": c.domain, "path": c.path,
                                    "secure": c.isSecure, "httpOnly": c.isHTTPOnly]
            if let e = c.expiresDate { p["expires"] = e.timeIntervalSince1970 }
            if let s = c.sameSitePolicy?.rawValue { p["sameSite"] = s }
            return p
        }
        return try? JSONSerialization.data(withJSONObject: arr)
    }

    private static func decode(_ d: Data) -> [HTTPCookie]? {
        guard let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return nil }
        return arr.compactMap { p in
            var props: [HTTPCookiePropertyKey: Any] = [.name: p["name"] ?? "", .value: p["value"] ?? "",
                                                      .domain: p["domain"] ?? "", .path: p["path"] ?? "/"]
            if (p["secure"] as? Bool) == true { props[.secure] = "TRUE" }
            if (p["httpOnly"] as? Bool) == true { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let e = p["expires"] as? Double { props[.expires] = Date(timeIntervalSince1970: e) }
            if let s = p["sameSite"] as? String { props[.sameSitePolicy] = s }
            return HTTPCookie(properties: props)
        }
    }

    // MARK: Keychain + 沙盒加密文件回退（兼容侧载重签名 Keychain 返回 -34018 等异常）

    private static func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    @discardableResult
    private static func keychainSet(_ data: Data, account: String) -> OSStatus {
        let q = baseQuery(account)
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var st = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if st == errSecItemNotFound { st = SecItemAdd(q.merging(attrs) { $1 } as CFDictionary, nil) }
        if st != errSecSuccess { DYLiveModel.log("DDACCOUNT keychain set status=\(st)") }
        return st
    }

    private static func keychainGet(account: String, quiet: Bool = false) -> (data: Data?, status: OSStatus) {
        var q = baseQuery(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st != errSecSuccess, !(quiet && st == errSecItemNotFound) { DYLiveModel.log("DDACCOUNT keychain get status=\(st)") }
        return (st == errSecSuccess ? out as? Data : nil, st)
    }

    private static func keychainDelete(account: String) {
        SecItemDelete(baseQuery(account) as CFDictionary)
    }

    /// 优先写 Keychain，同时写入沙盒 AES-GCM 加密备份（防侧载重签名 Keychain 权限异常或跨进程读取失败）
    @discardableResult
    private static func secretSet(_ data: Data, account: String) -> Bool {
        let st = keychainSet(data, account: account)
        let fbOk = fallbackSet(data, account: account)
        if st == errSecSuccess {
            DYAccountStore.shared.lastStorageBackend = "kc"
            return true
        }
        DYAccountStore.shared.lastStorageBackend = fbOk ? "fb(\(st))" : "err(\(st))"
        return fbOk
    }

    /// 优先读 Keychain；若 Keychain 失败或缺失，自动回退读取沙盒 AES-GCM 加密备份
    private static func secretGet(account: String, quiet: Bool = false) -> Data? {
        let kc = keychainGet(account: account, quiet: quiet)
        if let d = kc.data {
            DYAccountStore.shared.lastStorageBackend = "kc"
            return d
        }
        if let fb = fallbackGet(account: account) {
            DYAccountStore.shared.lastStorageBackend = kc.status == errSecItemNotFound ? "fb" : "fb(\(kc.status))"
            return fb
        }
        if kc.status != errSecSuccess && kc.status != errSecItemNotFound {
            DYAccountStore.shared.lastStorageBackend = "err(\(kc.status))"
        }
        return nil
    }

    private static var fallbackDir: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        var dir = base.appendingPathComponent("dd-auth-fallback-v1", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                     attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var rv = URLResourceValues(); rv.isExcludedFromBackup = true
            try? dir.setResourceValues(rv)
        }
        return dir
    }

    private static func fallbackKey() -> SymmetricKey? {
        guard let dir = fallbackDir else { return nil }
        var keyURL = dir.appendingPathComponent(".k")
        if let raw = try? Data(contentsOf: keyURL), raw.count == 32 {
            return SymmetricKey(data: raw)
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else { return nil }
        let keyData = Data(bytes)
        do {
            try keyData.write(to: keyURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var rv = URLResourceValues(); rv.isExcludedFromBackup = true
            try? keyURL.setResourceValues(rv)
            return SymmetricKey(data: keyData)
        } catch {
            return nil
        }
    }

    private static func fallbackFile(for account: String) -> URL? {
        guard let dir = fallbackDir else { return nil }
        let hash = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(hash + ".bin")
    }

    private static func fallbackSet(_ data: Data, account: String) -> Bool {
        guard let key = fallbackKey(), var url = fallbackFile(for: account),
              let box = try? AES.GCM.seal(data, using: key),
              let sealed = box.combined else { return false }
        do {
            try sealed.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var rv = URLResourceValues(); rv.isExcludedFromBackup = true
            try? url.setResourceValues(rv)
            return true
        } catch {
            return false
        }
    }

    private static func fallbackGet(account: String) -> Data? {
        guard let key = fallbackKey(), let url = fallbackFile(for: account),
              let raw = try? Data(contentsOf: url),
              let box = try? AES.GCM.SealedBox(combined: raw),
              let plain = try? AES.GCM.open(box, using: key) else { return nil }
        return plain
    }

    private static func fallbackDelete(account: String) {
        guard let url = fallbackFile(for: account) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

extension Notification.Name {
    /// 信息页右侧栏「账号」→ 让嵌在里面的「我的」弹账号页
    static let dyOpenAccounts = Notification.Name("douduo.openAccounts")
}

/// 「我的」→ 账号：列出存着的账号，切换 / 添加 / 退出 / 移除
struct DYAccountsScreen: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = DYAccountStore.shared
    /// 切换 / 退出完成后让外层重载（签名页 + 推荐流 + 我的）
    let onChanged: () -> Void
    /// 添加账号：外层先退出当前登录态再弹登录页
    let onAddAccount: () -> Void
    @State private var working: String?
    @State private var failed: String?
    @State private var confirmSignOut = false
    @State private var removing: DYSavedAccount?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.accounts) { a in
                        Button {
                            guard working == nil else { return }
                            working = a.id
                            Task {
                                // 打勾只代表记录里的当前账号；本机登录 cookie 已经丢了时点它要把快照换回来，不能当成无操作
                                if a.id == store.currentID, await DYLoginState.hasSession() { working = nil; return }
                                let ok = await store.switchTo(a)
                                working = nil
                                if ok { onChanged(); dismiss() }
                                else { failed = "「\(a.name)」的登录已失效，请移除后重新添加" }
                            }
                        } label: { row(a) }
                        .accessibilityIdentifier("douyin.account.\(a.id)")
                        .swipeActions {
                            Button("移除", role: .destructive) { removing = a }
                        }
                    }
                } header: { Text("已保存的账号") } footer: {
                    Text("登录过的账号会存在这台手机上，点一下直接切换，不用重新输验证码。抖音那边登录失效后需要重新添加。")
                }
                Section {
                    Button("添加账号", systemImage: "person.badge.plus") { onAddAccount(); dismiss() }
                        .accessibilityIdentifier("douyin.account.add")
                    if store.currentID != nil {
                        Button("退出当前账号", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { confirmSignOut = true }
                            .accessibilityIdentifier("douyin.account.signout")
                    }
                }
                if let failed { Section { Text(failed).foregroundStyle(.red).font(.footnote) } }
            }
            #if DEBUG
            .onAppear { store.seedFakeAccountsIfNeeded() }
            #endif
            .navigationTitle("账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭", systemImage: "xmark") { dismiss() } } }
            .confirmationDialog("退出当前账号？", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("退出", role: .destructive) {
                    Task { await store.signOut(forget: true); onChanged(); dismiss() }
                }
            } message: { Text("会删除这个账号在本机的登录信息和消息缓存，下次要重新登录。") }
            .confirmationDialog("移除「\(removing?.name ?? "")」？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible) {
                Button("移除", role: .destructive) { if let r = removing { store.remove(r) }; removing = nil }
            } message: { Text("会删除这个账号在本机的登录信息和消息缓存，下次要重新登录。") }
        }
    }

    private func row(_ a: DYSavedAccount) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: a.avatar.flatMap(URL.init(string:))) { img in img.resizable().scaledToFill() }
                placeholder: { Color.primary.opacity(0.1) }
                .frame(width: 40, height: 40).clipShape(Circle())
            Text(a.name).foregroundStyle(.primary)
            Spacer()
            if working == a.id { ProgressView() }
            else if a.id == store.currentID { Image(systemName: "checkmark").foregroundStyle(.tint) }
        }
    }
}

/// 往 www.douyin.com 的 localStorage 写值的临时网页：空白 HTML、源设成 www.douyin.com，不联网、不跑抖音脚本。
/// 和所有后台网页共用默认网站数据存储，写进去的值它们重新开页后就能读到。
@MainActor
final class DYWebStorageWriter: NSObject, WKNavigationDelegate {
    private var web: WKWebView?
    private var loaded: CheckedContinuation<Bool, Never>?

    func write(_ entries: [String: String]) async -> Int? {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: cfg)
        web.navigationDelegate = self
        self.web = web
        defer { web.navigationDelegate = nil; self.web = nil }
        let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            loaded = c
            web.loadHTMLString("<!doctype html><title></title>", baseURL: URL(string: "https://www.douyin.com/")!)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.finish(false)
            }
        }
        guard ok else { DYLiveModel.log("DDACCOUNT web-storage page-timeout"); return nil }
        do {
            let n = try await web.callAsyncJavaScript(DYWebStorageScript.write, arguments: ["entries": entries], contentWorld: .page)
            return (n as? NSNumber)?.intValue
        } catch {
            DYLiveModel.log("DDACCOUNT web-storage write-failed \(String(describing: (error as? WKError)?.code))")
            return nil
        }
    }

    private func finish(_ ok: Bool) {
        guard let c = loaded else { return }
        loaded = nil
        c.resume(returning: ok)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(false) }
}
