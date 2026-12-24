import Foundation
import SwiftUI
import WebKit

/// 登录态守护。
///
/// 真机日志实证（19:04:37–39）：App 启动后，后台停着的私信网页（/chat）在打开 2 秒内由网页自己的脚本
/// 发了 `www.douyin.com/passport/web/logout/`；抖多原生代码没有调用任何登出（无 DDACCOUNT sign-out）。
/// 随后评论 code 8、信息页账号核对发现身份 cookie 变了。网页为什么要登出（服务端先吊销 / 页面自身逻辑）暂未查明。
///
/// 三件事：
/// 1. 后台网页（签名页、私信页、直播评论区、转发页）一律拦下 `passport/web/logout` 请求——
///    抖多的「退出登录」本来就只清本机 cookie、从不调抖音登出接口（见 DYAccountStore），
///    后台页面无人操作却去登出，只会作废这份凭据，存着的账号也切不回来。
/// 2. 本机 sessionid 从「有」变「没有」且不是 App 自己退出/切换时，弹「抖音登录已失效」，可直接去重新登录。
/// 3. sessionid 还在、但私信和个人资料接口都说未登录（抖音作废了这次登录）：同样弹一次，并停掉私信轮询。
enum DYLogoutBlock {
    static let identifier = "dd-block-web-logout-v3"
    /// WebKit 内容规则（严禁使用正则 `|` 分支，WKContentRuleList 编译器不支持 disjunction，必须拆成独立规则）
    static let rules = #"[{"trigger":{"url-filter":"douyin\\.com/passport/web/logout"},"action":{"type":"block"}},{"trigger":{"url-filter":"douyin\\.com/passport/user/logout"},"action":{"type":"block"}},{"trigger":{"url-filter":"douyin\\.com/passport/general/logout"},"action":{"type":"block"}},{"trigger":{"url-filter":"sso\\.douyin\\.com/.*logout"},"action":{"type":"block"}}]"#
    /// 零窗口同步拦截脚本：在 WKContentRuleList 异步编译完成之前即在 documentStart 拦住登出请求；
    /// 使用 native(fn, orig) 保留原生 toString()（防止提前击穿 DouyinFeedView 的 sdkReady() 与安全 SDK 校验）；
    /// 命中登出时返回网络阻断错误（严禁伪造 200 success，避免前端误以为登出成功而主动清空本地登录态）
    private static let syncBlockJS = #"""
    (function(){
      if (window.__ddLogoutBlockInstalled) return;
      window.__ddLogoutBlockInstalled = true;
      const fnToString = Function.prototype.toString;
      const native = (fn, orig) => {
        try {
          Object.defineProperty(fn, 'toString', {
            value: function() { return fnToString.call(orig); },
            configurable: true,
            writable: true
          });
        } catch (e) {}
        return fn;
      };
      const urlOf = u => typeof u === 'string' ? u : (u && typeof u.url === 'string' ? u.url : String(u || ''));
      const isLogout = u => {
        const s = urlOf(u);
        return /\/passport\/(web|user|general)\/logout/i.test(s) || /sso\.douyin\.com\/.*logout/i.test(s);
      };
      const origFetch = window.fetch;
      if (typeof origFetch === 'function') {
        window.fetch = native(function(input, init) {
          if (isLogout(input)) {
            return Promise.reject(new TypeError('Blocked logout request'));
          }
          return origFetch.apply(this, arguments);
        }, origFetch);
      }
      const origOpen = XMLHttpRequest.prototype.open;
      const origSend = XMLHttpRequest.prototype.send;
      if (typeof origOpen === 'function' && typeof origSend === 'function') {
        XMLHttpRequest.prototype.open = native(function(m, u) {
          this.__ddBlockLogout = isLogout(u);
          return origOpen.apply(this, arguments);
        }, origOpen);
        XMLHttpRequest.prototype.send = native(function() {
          if (this.__ddBlockLogout) {
            const x = this;
            setTimeout(() => {
              try {
                x.dispatchEvent(new Event('error'));
                x.dispatchEvent(new Event('loadend'));
              } catch (e) {}
            }, 0);
            return;
          }
          return origSend.apply(this, arguments);
        }, origSend);
      }
      if (typeof navigator.sendBeacon === 'function') {
        const origBeacon = navigator.sendBeacon;
        navigator.sendBeacon = native(function(u, d) {
          return isLogout(u) ? false : origBeacon.apply(this, arguments);
        }, origBeacon);
      }
    })();
    """#

    @MainActor private static var list: WKContentRuleList?
    @MainActor private static var preparing = false
    @MainActor private static var waiting: [WeakController] = []
    private final class WeakController { weak var value: WKUserContentController?; init(_ v: WKUserContentController) { value = v } }

    @MainActor private static func finishReady(_ compiled: WKContentRuleList?) {
        preparing = false
        if let compiled {
            list = compiled
            let pending = waiting.compactMap(\.value)
            waiting = []
            pending.forEach { $0.add(compiled) }
            DYLiveModel.log("DDSESSION logout-block ready late=\(pending.count)")
        }
    }

    /// App 启动就准备（优先命中本地已编译规则缓存，未命中再编译）
    @MainActor static func prepare() {
        guard list == nil, !preparing else { return }
        preparing = true
        let store = WKContentRuleListStore.default()
        store?.lookUpContentRuleList(forIdentifier: identifier) { existing, _ in
            Task { @MainActor in
                if let existing {
                    finishReady(existing)
                    return
                }
                store?.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rules) { compiled, error in
                    Task { @MainActor in
                        if compiled == nil {
                            DYLiveModel.log("DDSESSION logout-block compile failed \(error?.localizedDescription ?? "-")")
                        }
                        finishReady(compiled)
                    }
                }
            }
        }
    }

    /// 后台网页加载前等待规则就绪（最多 timeout 秒，超时仍由 syncBlockJS 兜底）
    @MainActor static func waitUntilReady(timeout: Double = 1.5) async {
        if list != nil { return }
        prepare()
        let deadline = Date().addingTimeInterval(timeout)
        while list == nil && preparing && Date() < deadline && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    /// 后台网页的配置里挂上拦截：先同步注入 documentStart 拦截脚本（0ms 无空窗），再挂 WKContentRuleList
    @MainActor static func install(in cfg: WKWebViewConfiguration) {
        cfg.userContentController.addUserScript(
            WKUserScript(source: syncBlockJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if let list { cfg.userContentController.add(list); return }
        waiting.append(WeakController(cfg.userContentController))
        prepare()
    }
}

@MainActor
final class DYSessionWatch: NSObject, WKHTTPCookieStoreObserver {
    static let shared = DYSessionWatch()
    private var last: String??
    private var started = false
    private var bootDone = false
    private var bootWaiters: [(id: UUID, cont: CheckedContinuation<Void, Never>)] = []
    /// App 自己在退出 / 切换账号 / 登录页里：这时 sessionid 消失是预期内的，不弹
    var suppressed = 0
    var loginScreenOpen = false

    /// 冷启动认证恢复栅栏：在启动自愈完成前挂起 UI/业务层的「未登录」判定（有 cookie 时 <5ms 即放行，最长等 timeout 秒）
    func waitUntilBootstrapped(timeout: Double = 3.5) async {
        if !started { start() }
        if bootDone { return }
        let waiterID = UUID()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if bootDone {
                cont.resume()
                return
            }
            bootWaiters.append((waiterID, cont))
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.finishBootWaiter(waiterID)
            }
        }
    }

    private func finishBootWaiter(_ id: UUID) {
        guard let idx = bootWaiters.firstIndex(where: { $0.id == id }) else { return }
        let entry = bootWaiters.remove(at: idx)
        entry.cont.resume()
    }

    private func markBootDone() {
        bootDone = true
        let pending = bootWaiters
        bootWaiters.removeAll()
        pending.forEach { $0.cont.resume() }
    }

    func start() {
        guard !started else { return }
        started = true
        WKWebsiteDataStore.default().httpCookieStore.add(self)
        Task {
            defer { markBootDone() }
            let initial = await DYLoginState.sessionValue()
            last = .some(initial)
            // 冷启动时 sessionid 已经不在（进程被杀前 WebKit 没把它留住）：基线直接是 nil，
            // 后面的 isLoss 永远不成立，快照也就没人去用。记录里还有当前账号或待晋升快照时在这里自愈一次。
            if Self.shouldRestoreAtLaunch(session: initial, hasCurrentAccount: DYAccountStore.shared.hasSavedSessionSnapshot) {
                DYLiveModel.log("DDSESSION launch without sessionid → try keychain restore")
                if await DYAccountStore.shared.restoreCurrentIfPossible(fromLaunch: true) {
                    last = .some(await DYLoginState.sessionValue())
                    DYNativeCookies.invalidate()
                    DYAccountStore.sessionDidChange()
                    DouyinBridge.primary?.reload()
                    DYStreakKeeper.shared.notifyAuthReady()
                    DYLiveModel.log("DDSESSION restored at launch, no prompt")
                }
            } else if let initial {
                // 冷启动仍有登录态：顺手把任何 session-only 认证 Cookie 升级为持久 Cookie，防止下次杀进程丢
                _ = await DYAccountStore.upgradeSessionCookiesInWebKit()
                DYAccountStore.diagLog(stage: "LAUNCH_BOOT", cause: "PRESENT", sid: initial, uid: DYAccountStore.shared.currentID)
            }
        }
    }

    /// 启动时：没有登录 cookie，但本机记着当前账号（没主动退出过）→ 该用快照恢复
    nonisolated static func shouldRestoreAtLaunch(session: String?, hasCurrentAccount: Bool) -> Bool {
        session == nil && hasCurrentAccount
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor in await self.check() }
    }

    private func check() async {
        let now = await DYLoginState.sessionValue()
        defer { last = .some(now) }
        guard case .some(let before) = last else { return }
        if Self.isLoss(before: before, now: now, suppressed: suppressed > 0 || loginScreenOpen) {
            DYLiveModel.log("DDSESSION lost sessionid (not by app) → try keychain restore")
            // 本机还存着这个账号的登录快照时先用它自愈一次；抖音自己把凭据作废了就恢复不了，
            // 只有这种情况才弹「重新登录」。冷却在 DYAccountStore 里，不会反复拉扯。
            Task { @MainActor in
                let restored = await DYAccountStore.shared.restoreCurrentIfPossible()
                if restored {
                    DYLiveModel.log("DDSESSION restored from keychain, no prompt")
                    DYNativeCookies.invalidate()
                    self.last = .some(await DYLoginState.sessionValue())
                    DYStreakKeeper.shared.notifyAuthReady()
                } else {
                    NotificationCenter.default.post(name: .dySessionLost, object: nil)
                }
            }
        } else if (before == nil) != (now == nil) {
            DYLiveModel.log("DDSESSION sessionid \(now == nil ? "gone" : "present") suppressed=\(suppressed > 0 || loginScreenOpen)")
        }
    }

    /// 只有「原来有登录、现在没了、又不是 App 自己做的」才算登录被弄丢
    nonisolated static func isLoss(before: String?, now: String?, suppressed: Bool) -> Bool {
        before != nil && now == nil && !suppressed
    }

    // MARK: - 抖音作废登录（本机 cookie 还在，服务端已不认）

    enum RevokeSource: String { case messages, profile }

    /// 已确认被作废的那份 sessionid，只放内存；换了新登录自然不再匹配
    private var revokedSession: String?
    private var promptPending = false
    private var probing = false
    private var lastProbe = Date.distantPast
    private var lastHealthy: Date?
    private var writes: [(name: String, at: Date)] = []

    /// 核对没有结论（断网、超时、滑块）时，隔这么久才再核对一次
    nonisolated static let probeCooldown: TimeInterval = 60

    /// 私信和个人资料两个接口都明确说未登录、期间登录没换过、也不是 App 自己在登录 / 切换，才算被作废
    nonisolated static func isRevoked(messagesLoggedOut: Bool, profileLoggedOut: Bool,
                                      before: String?, now: String?, suppressed: Bool) -> Bool {
        messagesLoggedOut && profileLoggedOut && before != nil && before == now && !suppressed
    }

    /// 接口正常返回：记下时间；之前若判过作废也一并撤销
    func noteHealthy() {
        lastHealthy = Date()
        revokedSession = nil
        promptPending = false
    }

    /// 记最近几次写操作的名字和时间，登录被作废时写进日志，用来对照先后
    func noteWrite(_ name: String) {
        writes.append((name, Date()))
        if writes.count > 8 { writes.removeFirst(writes.count - 8) }
    }

    /// 当前这份登录是否已确认被作废
    func currentIsRevoked() async -> Bool {
        guard let revokedSession else { return false }
        return await DYLoginState.sessionValue() == revokedSession
    }

    /// 同一份登录只提示一次：谁先取到谁提示
    func claimPrompt() -> Bool {
        defer { promptPending = false }
        return promptPending
    }

    /// 一个接口说未登录后，用另一个接口再核对一次。返回 true = 这次刚确认被作废。
    @discardableResult
    func confirmRevoked(source: RevokeSource, notify: Bool = true) async -> Bool {
        if started, !bootDone { await waitUntilBootstrapped() }
        guard !probing, suppressed == 0, !loginScreenOpen,
              Date().timeIntervalSince(lastProbe) >= Self.probeCooldown else { return false }
        probing = true
        defer { probing = false }
        guard let before = await DYLoginState.sessionValue(), before != revokedSession else { return false }
        lastProbe = Date()
        let other: Bool
        switch source {
        case .messages: other = await Self.profileSaysLoggedOut()
        case .profile: other = await Self.messagesSayLoggedOut()
        }
        let now = await DYLoginState.sessionValue()
        guard Self.isRevoked(messagesLoggedOut: source == .messages || other,
                             profileLoggedOut: source == .profile || other,
                             before: before, now: now, suppressed: suppressed > 0 || loginScreenOpen) else {
            DYLiveModel.log("DDSESSION revoke check src=\(source.rawValue) other=\(other) → not confirmed")
            return false
        }
        revokedSession = before
        promptPending = true
        let at = Date()
        let healthy = lastHealthy.map { "\(Int(at.timeIntervalSince($0)))s" } ?? "-"
        let recent = writes.map { "\($0.name)@\(Int(at.timeIntervalSince($0.at)))s" }.joined(separator: ",")
        DYLiveModel.log("DDSESSION revoked by server (cookie present) src=\(source.rawValue) lastOK=\(healthy) writes=\(recent.isEmpty ? "-" : recent)")
        if notify { NotificationCenter.default.post(name: .dySessionLost, object: DYSessionLostAlert.revoked) }
        return true
    }

    private static func profileSaysLoggedOut() async -> Bool {
        guard let bridge = DouyinBridge.primary else { return false }
        do { _ = try await bridge.selfProfile(); return false } catch { return DYCommentRecoveryScreen.saysLoggedOut(error) }
    }

    private static func messagesSayLoggedOut() async -> Bool {
        do { _ = try await DYNativeIM.shared.loadConversations(maxPages: 1); return false } catch {
            if case DYIMError.noLogin = error { return true }
            if let imErr = error as? DYIMError, imErr.isAuthFatal { return true }
            return false
        }
    }
}

extension Notification.Name {
    /// 抖音登录不能用了：本机 cookie 被清掉，或被抖音作废（object 为 DYSessionLostAlert.revoked）
    static let dySessionLost = Notification.Name("douduo.sessionLost")
}

/// 根界面挂一次：登录丢了弹提示，可直接去登录
struct DYSessionLostAlert: ViewModifier {
    static let revoked = "revoked"
    var onRelogin: () -> Void
    @State private var show = false
    @State private var byServer = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .dySessionLost)) { note in
                let revoked = note.object as? String == Self.revoked
                Task { @MainActor in await present(revoked: revoked) }
            }
            .alert("抖音登录已失效", isPresented: $show) {
                Button("重新登录") { onRelogin() }
                Button("稍后", role: .cancel) {}
            } message: {
                Text(byServer
                     ? "抖音那边已经不认这次登录了，评论、私信、关注要重新登录后才能用。未发出的评论草稿还在。"
                     : "本机的抖音登录被清掉了，评论、私信、关注要重新登录后才能用。未发出的评论草稿还在。")
            }
    }

    /// 上面盖着别的页面时根界面弹不出来，等它关掉再弹；等的期间已经重新登录就不弹了
    @MainActor private func present(revoked: Bool) async {
        while Self.covered {
            guard !Task.isCancelled else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
        guard !Task.isCancelled else { return }
        if revoked {
            guard await DYSessionWatch.shared.currentIsRevoked(), DYSessionWatch.shared.claimPrompt() else { return }
        } else {
            guard !(await DYLoginState.hasSession()) else { return }
        }
        byServer = revoked
        show = true
    }

    @MainActor private static var covered: Bool {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first(where: \.isKeyWindow)?.rootViewController?.presentedViewController != nil
    }
}
