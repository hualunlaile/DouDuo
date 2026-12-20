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
    private static let service = "me.rrmm.douduo.accounts"
    /// 自动恢复的冷却时间。抖音真的把凭据作废时别反复灌旧 cookie，越试越像机器人。
    private static let autoRestoreCooldown: TimeInterval = 60 * 60
    private static var lastAutoRestore = Date.distantPast
    private var autoSaveStarted = false

    init() {
        if let d = UserDefaults.standard.data(forKey: Self.listKey),
           let a = try? JSONDecoder().decode([DYSavedAccount].self, from: d) { accounts = a }
        currentID = UserDefaults.standard.string(forKey: Self.currentKey)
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

    private static func hasValidSessionCookie(_ cookies: [HTTPCookie]) -> Bool {
        let now = Date()
        return cookies.contains { c in
            (c.name == "sessionid" || c.name == "sessionid_ss")
                && !c.value.isEmpty
                && (c.expiresDate == nil || c.expiresDate! > now)
        }
    }

    /// 当前登录的人：把这份登录 cookie 存起来（同一个 uid 覆盖）
    func remember(_ user: DYUser) async {
        guard !user.uid.isEmpty else { return }
        let cookies = await Self.douyinCookies()
        guard Self.hasValidSessionCookie(cookies) else { return }
        guard let blob = Self.encode(cookies) else { return }
        Self.keychainSet(blob, account: user.uid)
        await Self.saveExtras(uid: user.uid, cookies: cookies)
        let entry = DYSavedAccount(id: user.uid, name: user.name, avatar: user.avatar, secUid: user.secUid, savedAt: Date())
        if let i = accounts.firstIndex(where: { $0.id == user.uid }) { accounts[i] = entry } else { accounts.append(entry) }
        currentID = user.uid
        persist()
        DYNativeCookies.invalidate()
        DYStreakKeeper.shared.notifyAuthReady()
        DYLiveModel.log("DDACCOUNT remember uid=…\(user.uid.suffix(4)) n=\(accounts.count) cookies=\(cookies.count)")
    }

    // MARK: 切换 / 退出 / 移除

    /// 切到存着的账号：整份登录快照换回去——cookie、网页安全 SDK 的密钥、原生扫码登录的 cookie 罐 / 票据 / 私钥。
    /// 只换 cookie 不够：登录绑着设备密钥，对不上的话写操作失败、严重时抖音直接作废登录（见 DYAccountLoginExtras）。
    func switchTo(_ account: DYSavedAccount) async -> Bool {
        guard let blob = Self.keychainGet(account: account.id), let cookies = Self.decode(blob), !cookies.isEmpty else {
            DYLiveModel.log("DDACCOUNT switch missing uid=…\(account.id.suffix(4))")
            return false
        }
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
        if let blob = Self.keychainGet(account: account.id, quiet: true), let cookies = Self.decode(blob) {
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
    }

    /// 当前账号的 cookie 刷新一份进 Keychain（只有当前 sessionid 非空且未过期才覆写，防止掉线态冲掉有效备份）
    private func refreshCurrentSnapshot() async {
        guard let id = currentID, accounts.contains(where: { $0.id == id }) else { return }
        let cookies = await Self.douyinCookies()
        guard Self.hasValidSessionCookie(cookies), let blob = Self.encode(cookies) else { return }
        Self.keychainSet(blob, account: id)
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
    /// 只在账号仍在列表里、快照里有 sessionid、且冷却时间已过时做；失败就交给上层弹重新登录。
    func restoreCurrentIfPossible() async -> Bool {
        guard let id = currentID, accounts.contains(where: { $0.id == id }),
              let blob = Self.keychainGet(account: id), let cookies = Self.decode(blob),
              cookies.contains(where: { $0.name == "sessionid" && !$0.value.isEmpty }) else {
            DYLiveModel.log("DDACCOUNT auto-restore skip: no saved snapshot")
            return false
        }
        let now = Date()
        guard now.timeIntervalSince(Self.lastAutoRestore) >= Self.autoRestoreCooldown else {
            DYLiveModel.log("DDACCOUNT auto-restore skip: cooldown")
            return false
        }
        Self.lastAutoRestore = now
        let store = WKWebsiteDataStore.default().httpCookieStore
        for c in cookies { await store.setCookie(c) }
        let extras = Self.loadExtras(id)
        if extras.hasNativeLogin { Self.importNativeLogin(extras) }
        _ = await Self.restoreWebStorage(extras.webStorage)
        let value = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            .first { $0.name == "sessionid" && $0.domain.hasSuffix("douyin.com") && !$0.value.isEmpty }?.value
        DYLiveModel.log("DDACCOUNT auto-restore uid=…\(id.suffix(4)) \(extras.logSummary) session=\(value == nil ? "fail" : "ok")")
        return value != nil
    }

    // MARK: 设备密钥快照（见 DYAccountLoginExtras）

    static func extrasAccount(_ uid: String) -> String { uid + "#extras" }

    private static func loadExtras(_ uid: String) -> DYAccountLoginExtras {
        keychainGet(account: extrasAccount(uid), quiet: true)
            .flatMap { try? JSONDecoder().decode(DYAccountLoginExtras.self, from: $0) } ?? DYAccountLoginExtras()
    }

    /// 读当前这份：签名页网页的安全 SDK 密钥；原生扫码登录只在它的 sessionid 就是当前登录时才算这个账号的
    private static func captureExtras(cookies: [HTTPCookie]) async -> DYAccountLoginExtras {
        var out = DYAccountLoginExtras()
        if let web = DouyinBridge.primary?.web, web.url?.host == "www.douyin.com",
           let raw = try? await web.callAsyncJavaScript(DYWebStorageScript.read, contentWorld: .page) as? [String: Any] {
            out.webStorage = DYAccountLoginExtras.filterWebStorage(raw)
        }
        let session = cookies.first { $0.name == "sessionid" }?.value
        if let st = DYNativeTicket.exportState(), let jarSession = DYCookieJar.shared.value("sessionid"), jarSession == session {
            out.nativeJar = DYCookieJar.shared.cookies
            out.nativeTicket = st.ticket
            out.nativeKey = st.key
        }
        return out
    }

    private static func saveExtras(uid: String, cookies: [HTTPCookie]) async {
        let merged = loadExtras(uid).merging(newer: await captureExtras(cookies: cookies))
        guard let d = try? JSONEncoder().encode(merged) else { return }
        keychainSet(d, account: extrasAccount(uid))
        DYLiveModel.log("DDACCOUNT extras saved uid=…\(uid.suffix(4)) \(merged.logSummary)")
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

    // MARK: Keychain

    private static func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private static func keychainSet(_ data: Data, account: String) {
        let q = baseQuery(account)
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var st = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if st == errSecItemNotFound { st = SecItemAdd(q.merging(attrs) { $1 } as CFDictionary, nil) }
        if st != errSecSuccess { DYLiveModel.log("DDACCOUNT keychain set status=\(st)") }
    }

    private static func keychainGet(account: String, quiet: Bool = false) -> Data? {
        var q = baseQuery(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st != errSecSuccess, !(quiet && st == errSecItemNotFound) { DYLiveModel.log("DDACCOUNT keychain get status=\(st)") }
        return st == errSecSuccess ? out as? Data : nil
    }

    private static func keychainDelete(account: String) {
        SecItemDelete(baseQuery(account) as CFDictionary)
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
