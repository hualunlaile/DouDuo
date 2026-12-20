#!/usr/bin/env python3
"""DouDuo v3.0.8 登录守护 & 自动续火花回归断言 (INV-LOGIN-1..2, INV-STREAK-1..4)."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1] / "DouDuo"

guard_src = (ROOT / "DYSessionGuard.swift").read_text(encoding="utf-8")
accounts_src = (ROOT / "DYAccounts.swift").read_text(encoding="utf-8")
webview_src = (ROOT / "DouyinWebView.swift").read_text(encoding="utf-8")
streak_src = (ROOT / "DYStreakKeeper.swift").read_text(encoding="utf-8")
sender_src = (ROOT / "DYChatWebSender.swift").read_text(encoding="utf-8")
bridge_src = (ROOT / "DYChatComposerBridge.swift").read_text(encoding="utf-8")
im_src = (ROOT / "DYNativeIM.swift").read_text(encoding="utf-8")

fail = 0


def check(ok: bool, msg: str) -> None:
    global fail
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok:
        fail += 1


# INV-LOGIN-1: 同步 atDocumentStart 拦截 logout + native toString 伪装 + waitUntilReady + decidePolicyFor 兜底
check(
    "atDocumentStart" in guard_src and "syncBlockJS" in guard_src and "logout" in guard_src,
    "INV-LOGIN-1a: DYLogoutBlock 同步注入 documentStart 登出拦截脚本",
)
check(
    "Function.prototype.toString" in guard_src and "Object.defineProperty(fn, 'toString'" in guard_src,
    "INV-LOGIN-1d: syncBlockJS 保留原生 toString 伪装，不提前击穿 sdkReady()",
)
check(
    "func waitUntilReady(" in guard_src and "DYLogoutBlock.waitUntilReady(" in sender_src,
    "INV-LOGIN-1b: DYChatWebSender 加载 /chat 前等待 DYLogoutBlock 就绪",
)
check(
    "/passport/web/logout" in webview_src and "decisionHandler(.cancel)" in webview_src,
    "INV-LOGIN-1c: DouyinWebView decidePolicyFor 同步拦截登出导航",
)

# INV-LOGIN-2: Keychain 快照非空且未过期 sessionid 保护 + 恢复后清原生缓存并唤醒续火花
check(
    "hasValidSessionCookie(" in accounts_src and "expiresDate" in accounts_src,
    "INV-LOGIN-2a: Keychain 快照写入前校验非空且未过期 sessionid",
)
check(
    "DYNativeCookies.invalidate()" in guard_src and "DYStreakKeeper.shared.notifyAuthReady()" in guard_src,
    "INV-LOGIN-2b: Keychain 自愈后立即失效 DYNativeCookies 并通知续火花",
)

# INV-STREAK-1: loadConversations 前严禁 guard selfUID > 0，且有 setFallbackSelfUID 兜底
for fn_name in ("func tick(", "func runNow("):
    pos = streak_src.index(fn_name)
    body_head = streak_src[pos : pos + 900]
    check(
        "DYNativeIM.shared.selfUID > 0" not in body_head,
        f"INV-STREAK-1a: {fn_name} 不再在 loadConversations 前因 selfUID==0 死锁退出",
    )
check(
    "func setFallbackSelfUID(" in im_src and "setFallbackSelfUID(" in streak_src,
    "INV-STREAK-1b: 支持数值型 currentID 兜底填充 selfUID",
)

# INV-STREAK-2: 禁止实例级全局 retryAt / failures，按 target.id 隔离退避
check(
    not re.search(r"^\s*private\s+var\s+(retryAt|failures)\b", streak_src, re.M)
    and "private var backoffs: [String: TargetBackoff]" in streak_src,
    "INV-STREAK-2: 退避表按 conversationID 独立隔离，无全局 retryAt/failures 连坐",
)

# INV-STREAK-3: 全局唯一常驻 /chat WebView 租约（严禁新开第二张 /chat 网页或调用 stopLoading） + actionJS 3000ms + 深层翻页
sender_code = re.sub(r"//[^\n]*", "", sender_src)
check(
    "DouyinWebContainer.instantiate" not in sender_code
    and "stopLoading(" not in sender_code
    and "acquireBackgroundLease(" in sender_code
    and "releaseBackgroundLease(" in sender_code,
    "INV-STREAK-3a (TC-01): DYChatWebSender 复用唯一常驻 /chat WebView 租约，绝不另开第二张 /chat 或拆毁网页",
)
check(
    "confirmation<=40" in bridge_src and "sleep(75)" in bridge_src,
    "INV-STREAK-3b: DYChatComposerBridge 发送清空确认窗口放宽至 3000ms (40x75ms)",
)
check(
    "loadMore" in sender_src and "scrollTop = sc.scrollHeight" in sender_src,
    "INV-STREAK-3c: openJS 支持深层会话自动翻页查找",
)

# INV-STREAK-4: 批次单 WebView 复用且今日均已完成时零创建
check(
    "static func withSession(" in sender_src
    and "if !toSend.isEmpty" in streak_src
    and "DYChatWebSender.withSession" in streak_src,
    "INV-STREAK-4: 多目标复用单张后台 /chat WebView，全部已完成时零创建",
)

# INV-COMPOSER-1..4: 重登建连 / 主动唤醒 / 完整点击+store兜底 / 手动重试强制重载
msg_src = (ROOT / "DouyinMessages.swift").read_text(encoding="utf-8")
probe_src = (ROOT / "DYDMProbe.swift").read_text(encoding="utf-8")
composer_src = (ROOT / "DYChatComposerModel.swift").read_text(encoding="utf-8")
check(
    "if DYDMProbe.enabled { DYChatWebSession.shared.noteAccountReset() }" not in msg_src
    and "DYChatWebSession.shared.noteAccountReset()" in msg_src,
    "INV-COMPOSER-1: 账号切换无条件通知 DYChatWebSession.noteAccountReset()",
)
check(
    "func ensureActiveWeb(" in probe_src and "ensureActiveWeb(for: chatModel)" in msg_src,
    "INV-COMPOSER-2: attachComposer 主动唤醒/创建后台 /chat WebView，消灭 no-web 死等",
)
check(
    "attachComposer(row, forceRecover: true)" in msg_src
    and "reloadChatAndWaitReady(" in msg_src
    and "func resetTransientLocks()" in composer_src,
    "INV-COMPOSER-3: 手动重试强制重载 /chat 并释放瞬态锁，附带诊断码",
)
check(
    "editorUnavailable" in msg_src and "no_editor" in msg_src and "pointerdown" in msg_src,
    "INV-COMPOSER-4: DYChatOpener 完整点击并真实验收编辑器，失败回落 conversationStore 翻页",
)

# INV-COOKIE / INV-IM / INV-STREAK v3.1.2 回归断言
api_src = (ROOT / "DYNativeAPI.swift").read_text(encoding="utf-8")
check(
    "markJarSessionRejected" in api_src and "loadWebOnly" in api_src and "imapi.douyin.com" in api_src and 'map["sessionid_ss"]' in api_src,
    "INV-COOKIE-1: DYNativeCookies 过滤过期/空墓碑、含 imapi 域、回填 sessionid_ss 且防旧 Jar 压盖 WebKit",
)
check(
    "case sessionRejected(" in im_src and "case noLocalCookie(" in im_src and "Self.isReadOnly(cmd)" in im_src and "sendViaPage(cmd, payload, identity: nil)" in im_src,
    "INV-IM-3STAGE: DYNativeIM 支持三级自愈（只读回退 WebView XHR）且精确区分本地缺 Cookie 与服务端拒收",
)
check(
    "imErr.isAuthFatal" in streak_src and "scheduleImmediateCatchUp()" in streak_src and "needsCatchUpPass" in streak_src,
    "INV-STREAK-5: 服务端明确拒收时熔断 30s 盲目重试，勾选新会话 1 秒防抖补发",
)
check(
    "matchFiber" in sender_src and "ambiguous-title" in sender_src and "pointerdown" in sender_src,
    "INV-STREAK-6: DYChatWebSender 支持 React Fiber ID + 唯一精确标题 DOM 点击兜底（防重名串发）",
)

# INV-PERSIST / INV-CHAT-KICK v3.1.3 回归断言 (T1..T7)
app_login_src = (ROOT / "DYAppLogin.swift").read_text(encoding="utf-8")
extras_src = (ROOT / "DouyinExtras.swift").read_text(encoding="utf-8")
cache_limit_src = (ROOT / "DYCacheLimit.swift").read_text(encoding="utf-8")
switch_src = (ROOT / "DYNativeSwitchScreen.swift").read_text(encoding="utf-8")

save_idx = app_login_src.index("savePendingLoginSnapshot(from: self.web)")
done_idx = app_login_src.index("savingTrust = false; busy = false; loggedIn = true")
check(
    save_idx < done_idx and "pendingAccountID" in accounts_src and "hasSavedSessionSnapshot" in accounts_src,
    "T1: confirmLogin 先 await savePendingLoginSnapshot(from: self.web) 再 loggedIn=true/dismiss，防杀进程丢会话",
)
check(
    "normalizedForPersistence(" in accounts_src and "upgradeSessionCookiesInWebKit(" in accounts_src and "sessionCookieFallbackTTL" in accounts_src,
    "T2: Session Cookie (expiresDate==nil) 持久化补齐 30 天过期时间并就地升级 WebKit Cookie",
)
check(
    "AES.GCM.seal" in accounts_src and "AES.GCM.open" in accounts_src and "fallbackSet(" in accounts_src and "fallbackGet(" in accounts_src,
    "T3: Keychain 失败/侧载重签名异常时具备沙盒 AES-GCM 加密文件兜底且退出/移除同步清理",
)
check(
    "func waitUntilBootstrapped(" in guard_src and "waitUntilBootstrapped()" in extras_src and "inPostLoginGraceWindow" in cache_limit_src,
    "T4: 冷启动认证恢复栅栏阻塞 DYMineScreen 误弹登录，且登录后 15s 宽限期跳过后台 WebKit removeData",
)
check(
    "case .markRead, .conversationSetting, .deleteMessage: false" in switch_src
    and "let guardHeaders = DYNativeTicket.hasTicket ? Self.officialGuardHeaders : [:]" in im_src
    and "action == .delete, DYNativeSwitch.conversationSetting.on" in msg_src,
    "T5: 网页登录态关闭自造 imapi 写操作（markRead/setting/delete）且 sendViaPage 严禁剥离 bd-ticket-guard 签名头",
)
check(
    '("browser_platform", "MacIntel")' in im_src and '("screen_width", "1440")' in im_src and 'userInterfaceIdiom == .pad ? "MacIntel" : "iPhone"' not in im_src,
    "T6: DYNativeIM.envelope 设备指纹与 Mac Safari UA 对齐，消除 Mac UA + iPhone 跨端冲突",
)
check(
    'return Promise.reject(new TypeError(\'Blocked logout request\'))' in guard_src
    and 'new Response(\'{"message":"success"}\'' not in guard_src
    and 'sso\\.douyin\\.com' in guard_src,
    "T7: DYLogoutBlock 拦截 logout 时拒绝请求（绝不伪造 200 success），并覆盖 sso.douyin.com 与 /passport/general/logout",
)

# INV-SINGLE-CHAT / INV-NO-STORM v3.1.4 回归断言 (TC-01..TC-04)
check(
    "prevented-duplicate" in webview_src and "DouyinBridge.beatWatchJS" in webview_src,
    "TC-01b: DouyinWebContainer.instantiate 内置全局单 /chat WebView 硬守卫并挂载 beatWatchJS",
)
check(
    "confirmInPage(" in sender_src and "attempts: 2, intervalMS: 3000" in streak_src and "attempts: 12" not in streak_src,
    "TC-02: 续火花回查首选零网络网页 IM 内存态确认，降级仅最多 2 次低频回查（间隔 3s，彻底消除 12x 裸 imapi 风暴）",
)
check(
    "waitForSecurityReady(" in sender_src and "tripSessionCircuitBreaker(" in streak_src and "no-security-sdk-key" in sender_src,
    "TC-03: 发送前强制检查 security-sdk 与 token/beat 门禁，遇 KICK/失效立即全局熔断暂停续火花",
)
check(
    "Double.random(in: 3.5...6.0)" in streak_src and "messages-visible" in streak_src and "for: .milliseconds(1500)" in sender_src,
    "TC-04: 多目标随机 3.5~6.0s 节奏、聊天页前台独占不抢占、发完留 1.5s ACK 缓冲不断开常驻 /chat 输入框",
)

print(f"checks failed={fail}")
sys.exit(1 if fail else 0)
