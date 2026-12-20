import Foundation
import SwiftUI
import WebKit

/// 登录态守护。
///
/// 真机日志实证（19:04:37–39）：App 启动后，后台停着的私信网页（/chat）在打开 2 秒内由网页自己的脚本
/// 发了 `www.douyin.com/passport/web/logout/`；抖多原生代码没有调用任何登出（无 DDACCOUNT sign-out）。
/// 随后评论 code 8、信息页账号核对发现身份 cookie 变了。网页为什么要登出（服务端先吊销 / 页面自身逻辑）暂未查明。
///
/// 两件事：
/// 1. 后台网页（签名页、私信页、直播评论区、转发页）一律拦下 `passport/web/logout` 请求——
///    抖多的「退出登录」本来就只清本机 cookie、从不调抖音登出接口（见 DYAccountStore），
///    后台页面无人操作却去登出，只会作废这份凭据，存着的账号也切不回来。
/// 2. 本机 sessionid 从「有」变「没有」且不是 App 自己退出/切换时，弹「抖音登录已失效」，可直接去重新登录。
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
}

extension Notification.Name {
    /// 本机抖音登录被清掉（不是 App 自己退出 / 切换）
    static let dySessionLost = Notification.Name("douduo.sessionLost")
}

/// 根界面挂一次：登录丢了弹提示，可直接去登录
struct DYSessionLostAlert: ViewModifier {
    var onRelogin: () -> Void
    @State private var show = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .dySessionLost)) { _ in show = true }
            .alert("抖音登录已失效", isPresented: $show) {
                Button("重新登录") { onRelogin() }
                Button("稍后", role: .cancel) {}
            } message: {
                Text("本机的抖音登录被清掉了，评论、私信、关注要重新登录后才能用。未发出的评论草稿还在。")
            }
    }
}
