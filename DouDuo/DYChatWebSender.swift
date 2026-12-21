import SwiftUI
import WebKit

/// 后台私信网页代发文字：复用全局唯一常驻 `/chat` WebView（通过 DYChatWebSession 单实例租约借用），
/// 等安全 SDK 与官方 IM 就绪后切到目标会话、写入官方输入框并触发发送，最后优先在网页 IM 内存态确认回执。
///
/// 架构红线（经真机 A/B 实证）：
/// - 严禁另开第二张 `/chat` WebView（双页并发读写 `security-sdk` localStorage 与双开 Frontier 长连接会直接触发服务端 KICK 作废整份登录）。
/// - 严禁在发完后调用 `stopLoading()` 或销毁常驻 `/chat` 网页（会撕毁官方输入框连接与令牌续期）。
@MainActor
enum DYChatWebSender {
    enum Outcome: Equatable {
        /// 官方输入框已清空（网页已提交发送）
        case submitted
        /// 网页没准备好 / 会话不在网页列表里 / 输入框不可用 / 页面已掉登录：确定没发出去
        case notSent(String)
        /// 点了发送但没等到输入框清空：可能发了也可能没发，不许重发
        case unconfirmed(String)
    }

    @MainActor
    final class Session {
        private let web: WKWebView
        private var readyChecked = false

        fileprivate init(web: WKWebView) {
            self.web = web
        }

        func send(_ text: String, conversationID: String, title: String = "",
                  sentAtMS: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000),
                  fallbackConfirm: (() async -> Bool)? = nil) async -> (outcome: Outcome, confirmed: Bool) {
            let t0 = Date()
            if !readyChecked {
                let gate = await DYChatWebSender.waitForSecurityReady(web, timeoutMS: 18000)
                guard gate == "ok" else {
                    DYLiveModel.log("DDCHATWEB send not-sent why=\(gate) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
                    return (.notSent(gate), false)
                }
                readyChecked = true
            }
            let id = "conversation:" + conversationID
            let outcome = await DYChatWebSender.runAfterReady(web, id: id, title: title, text: text)
            DYLiveModel.log("DDCHATWEB send \(DYChatWebSender.label(outcome)) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            if case .notSent = outcome { return (outcome, false) }
            // 首选零网络请求通道：在唯一常驻 `/chat` 网页的 IM SDK 内存态确认发送回执（最多 6 秒）
            let inPageOK = await DYChatWebSender.confirmInPage(web, conversationID: conversationID, text: text, sinceMS: sentAtMS)
            if inPageOK {
                DYLiveModel.log("DDCHATWEB confirm ok=true via=inpage ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
                return (outcome, true)
            }
            guard let fallbackConfirm else { return (outcome, false) }
            let ok = await fallbackConfirm()
            DYLiveModel.log("DDCHATWEB confirm ok=\(ok) via=fallback ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            return (outcome, ok)
        }
    }

    /// 借用全局唯一常驻 `/chat` WebView 执行批次发送；结束后保留 1.5s ACK 缓冲再归还停泊态（绝不拆网页）
    static func withSession(owner: String = "streak", allowWhenMessagesVisible: Bool = false, _ body: (Session) async -> Void) async -> String? {
        await DYLogoutBlock.waitUntilReady(timeout: 1.5)
        switch DYChatWebSession.shared.acquireBackgroundLease(owner: owner, allowWhenMessagesVisible: allowWhenMessagesVisible) {
        case .failure(let err):
            return err.rawValue
        case .success(let web):
            defer { DYChatWebSession.shared.releaseBackgroundLease(owner: owner) }
            let session = Session(web: web)
            await body(session)
            // 留出 1.5s 缓冲让常驻网页完成 ACK 回执与本地持久化，再恢复停泊态
            try? await Task.sleep(for: .milliseconds(1500))
            return nil
        }
    }

    /// 单条发送快捷入口（内部复用全局唯一 `/chat` 单实例租约，兼容消息页内队列降级代发，绝不双开第二张 `/chat`）
    static func send(_ text: String, conversationID: String, title: String = "",
                     confirm: (() async -> Bool)? = nil) async -> (outcome: Outcome, confirmed: Bool) {
        var result: (Outcome, Bool) = (.notSent("session-error"), false)
        if let err = await withSession(owner: "chat-queue", allowWhenMessagesVisible: true, { session in
            result = await session.send(text, conversationID: conversationID, title: title, fallbackConfirm: confirm)
        }) {
            return (.notSent(err), false)
        }
        return result
    }

    /// 发送前安全门禁：
    /// 1. 页面停留在 `/chat` 且加载完成、未弹登录框；
    /// 2. `window.conversationStore` 已挂载；
    /// 3. `localStorage` 具备 `security-sdk/` 密钥且已完成 `/passport/token/beat/web`（或页面已稳定初始化超过 3.5 秒）。
    private static func waitForSecurityReady(_ web: WKWebView, timeoutMS: Int) async -> String {
        let imOK = await DYChatOpener.waitForIM(web, timeoutMS: min(timeoutMS, 14000))
        guard imOK else { return "im-not-ready" }
        let deadline = Date().addingTimeInterval(Double(max(3000, timeoutMS / 3)) / 1000.0)
        var lastState = "security-not-ready"
        while Date() < deadline && !Task.isCancelled {
            let state = (try? await web.callAsyncJavaScript(securityGateJS, arguments: [:], contentWorld: .page)) as? String ?? "js-error"
            if state == "ok" { return "ok" }
            if state == "web-logged-out" { return state }
            lastState = state
            try? await Task.sleep(for: .milliseconds(300))
        }
        return lastState
    }

    static let securityGateJS = #"""
    const path = location.pathname || '';
    if (!path.startsWith('/chat')) return 'not-chat-page';
    const bodyTxt = (document.body?.innerText || '').slice(0, 400);
    if (/扫码登录|验证码登录|登录后即可/.test(bodyTxt) && !document.querySelector('[data-e2e="conversation-item"]')) {
      return 'web-logged-out';
    }
    if (document.readyState !== 'complete') return 'doc-loading';
    let hasSDKKey = false;
    try {
      for (const k of Object.keys(localStorage)) {
        if (k.startsWith('security-sdk/') && localStorage.getItem(k)) { hasSDKKey = true; break; }
      }
    } catch (e) {}
    if (!hasSDKKey) return 'no-security-sdk-key';
    const beatAt = Number(window.__ddBeatAt || 0);
    const hasStore = !!(window.conversationStore && (window.conversationStore.conversationMap?.size > 0 || document.querySelector('[data-e2e="conversation-item"]')));
    if (!hasStore) return 'no-conversation-store';
    if (beatAt > 0 || performance.now() >= 3500) return 'ok';
    return 'waiting-token-beat';
    """#

    /// 零网络回查：在常驻 `/chat` 网页的 IM SDK / `conversationStore` 内存态检查刚发出的消息是否落定（每 1s 查一次，最多 6 次）
    private static func confirmInPage(_ web: WKWebView, conversationID: String, text: String, sinceMS: UInt64) async -> Bool {
        for attempt in 0..<6 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(1000)) }
            let hit = (try? await web.callAsyncJavaScript(
                inPageConfirmJS,
                arguments: ["cid": conversationID, "text": text, "since": Double(sinceMS)],
                contentWorld: .page
            )) as? String
            if hit == "confirmed" { return true }
        }
        return false
    }

    static let inPageConfirmJS = #"""
    const store = window.conversationStore;
    const conv = store?.conversationMap?.get?.(cid) || store?.strangerConversationMap?.get?.(cid);
    if (!conv) return 'no-conv';
    const checkMsg = (m) => {
      if (!m) return false;
      const status = Number(m.status ?? m.msgStatus ?? 0);
      if (status !== 0 && status !== 2) return false;
      const sid = String(m.serverId || m.server_id || m.serverMessageId || '');
      if (!sid || sid === '0') return false;
      let ts = Number(m.createdAt || m.createTime || m.created_at || 0);
      if (ts > 0 && ts < 1e12) ts *= 1000;
      if (ts > 0 && ts + 3000 < since) return false;
      const isSelf = m.isFromMe === true || m.isSelf === true || m.senderType === 1 || m.direction === 1;
      let raw = '';
      if (typeof m.content === 'string') {
        try { raw = JSON.parse(m.content)?.text || m.content; } catch (e) { raw = m.content; }
      } else if (m.content && typeof m.content.text === 'string') {
        raw = m.content.text;
      } else if (typeof m.text === 'string') {
        raw = m.text;
      }
      if (raw && raw.trim() === text.trim() && (isSelf || ts >= since - 3000)) return true;
      return false;
    };
    if (checkMsg(conv.lastMessage)) return 'confirmed';
    const lists = [conv.messages, conv.messageList, conv._messages, store?.curMessageList];
    for (const l of lists) {
      if (Array.isArray(l)) {
        for (let i = l.length - 1; i >= Math.max(0, l.length - 10); i--) {
          if (checkMsg(l[i])) return 'confirmed';
        }
      }
    }
    return 'pending';
    """#

    private static func runAfterReady(_ web: WKWebView, id: String, title: String, text: String) async -> Outcome {
        let opened = (try? await web.callAsyncJavaScript(openJS, arguments: ["id": id, "title": title], contentWorld: .page)) as? String ?? "js-error"
        guard opened == "ok" else { return .notSent("open-\(opened)") }
        let current: String
        do {
            current = try await DYChatComposerBridge.read(web, id: id, height: 56, bottom: 0).text
        } catch {
            return .notSent("editor-unavailable")
        }
        do {
            _ = try await DYChatComposerBridge.edit(web, id: id, previous: current, text: text)
        } catch {
            return .notSent("draft-\((error as? DYChatComposerBridge.EditFailure)?.rawValue ?? "bridge")")
        }
        do {
            let r = try await DYChatComposerBridge.act(web, id: id, action: .send, expected: text,
                                                      selection: NSRange(location: (text as NSString).length, length: 0))
            return r.text.isEmpty ? .submitted : .unconfirmed("draft-left")
        } catch DYChatComposerBridge.EditFailure.sendUnavailable {
            return .notSent("send-unavailable")
        } catch {
            return .unconfirmed("\((error as? DYChatComposerBridge.EditFailure)?.rawValue ?? "bridge")")
        }
    }

    /// 优先经 conversationStore 切会话（支持自动翻页）；store 不可用或未命中时回退 React Fiber 精确 ID / 唯一精确标题 DOM 点击
    static let openJS = #"""
    const cid = id.startsWith('conversation:') ? id.slice('conversation:'.length) : id;
    const editorSel = '[class*="messageMsgInputinputRow"] [contenteditable]:not([contenteditable="false"])';
    const findEditor = () => {
      const p = document.querySelector(editorSel);
      if (p && p.isConnected) return p;
      for (const el of document.querySelectorAll('[contenteditable]:not([contenteditable="false"])')) {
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
    const fireClick = (el) => {
      el.scrollIntoView?.({ block: 'nearest' });
      const opts = { bubbles: true, cancelable: true, view: window, buttons: 1 };
      for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click']) {
        const Ctor = type.startsWith('pointer') && window.PointerEvent ? PointerEvent : MouseEvent;
        el.dispatchEvent(new Ctor(type, opts));
      }
    };
    const matchFiber = (el) => {
      const fk = Object.keys(el).find(k => k.startsWith('__reactFiber') || k.startsWith('__reactProps'));
      if (!fk) return false;
      let cur = el[fk], d = 0;
      while (cur && d < 8) {
        const p = cur.memoizedProps || cur.pendingProps || cur;
        const c = p?.conversation || p?.item || p?.data || p;
        const foundId = String(c?.conversationId || c?.id || c?.shortId || '');
        if (foundId && foundId === cid) return true;
        cur = cur.return; d++;
      }
      return false;
    };

    let switched = false;
    const store = window.conversationStore;
    if (store && typeof store.setCurConversation === 'function') {
      let conv = null, loadAttempts = 0;
      for (let i = 0; i < 24 && !conv; i++) {
        conv = store.conversationMap?.get?.(cid) || store.strangerConversationMap?.get?.(cid) || null;
        if (!conv) {
          if (i >= 6 && i % 6 === 0 && loadAttempts < 3) {
            loadAttempts++;
            try { store.loadMore?.(); } catch (e) {}
            try { store.fetchConversations?.(); } catch (e) {}
            try {
              const item = document.querySelector('[data-e2e="conversation-item"]');
              let sc = item?.parentElement;
              while (sc && sc.scrollHeight <= sc.clientHeight + 20) sc = sc.parentElement;
              if (sc) sc.scrollTop = sc.scrollHeight;
            } catch (e) {}
          }
          await new Promise(r => setTimeout(r, 250));
        }
      }
      if (conv) {
        store.setCurConversation(conv, 'click_conversation');
        switched = await waitEditor(3000);
      }
    }

    if (!switched) {
      const rows = Array.from(document.querySelectorAll('[data-e2e="conversation-item"], [role="listitem"]'))
        .filter(el => el.offsetParent !== null);
      let targetRow = rows.find(r => (r.getAttribute('data-conversation-id') || r.getAttribute('data-id')) === cid || matchFiber(r)) || null;
      if (!targetRow) {
        const want = String(title || '').trim();
        if (want) {
          const exact = rows.filter(r => Array.from(r.querySelectorAll('span, div, p'))
            .filter(n => n.children.length === 0)
            .some(n => (n.textContent || '').trim() === want));
          if (exact.length === 1) targetRow = exact[0];
          else if (exact.length > 1) return 'ambiguous-title';
        }
      }
      if (!targetRow) return store ? 'not-in-list' : 'no-store';
      fireClick(targetRow);
      switched = await waitEditor(4000);
    }

    if (!switched) return 'no-editor';
    window.__ddNativeChatID = id;
    return 'ok';
    """#

    private static func label(_ o: Outcome) -> String {
        switch o {
        case .submitted: "submitted"
        case .notSent(let why): "not-sent why=\(why)"
        case .unconfirmed(let why): "unconfirmed why=\(why)"
        }
    }
}
