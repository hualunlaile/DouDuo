import SwiftUI
import WebKit

/// 后台私信网页代发文字：自己开一个看不见的 /chat 网页，切到指定会话，把文字写进官方输入框，再点官方发送按钮。
///
/// 私信不能走 imapi 直发（风控会回 KICK 并作废整份登录），只有出自官方网页输入框的消息才安全。
/// 这里专给「没有界面」的发送用（自动续火花）：不动信息页那张私信网页，也不碰 DYChatOpener 的全局状态。
/// 同批次多目标复用同一张后台网页，所有 confirm 回查都在拆除网页之前做完。
@MainActor
enum DYChatWebSender {
    enum Outcome: Equatable {
        /// 官方输入框已清空（网页已提交发送）
        case submitted
        /// 网页没准备好 / 会话不在网页列表里 / 输入框不可用：确定没发出去
        case notSent(String)
        /// 点了发送但没等到输入框清空：可能发了也可能没发，不许重发
        case unconfirmed(String)
    }

    /// 放在屏内左上角 1×1（alpha=0.01、不截获点击）：避免负坐标被 WebKit 判定为离屏严重节流 JS 计时器
    private static let holder: UIView = {
        let v = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        v.isUserInteractionEnabled = false
        v.clipsToBounds = true
        v.alpha = 0.01
        return v
    }()
    private static var busy = false

    @MainActor
    final class Session {
        private let web: WKWebView
        private let model: DouyinWebModel
        private var imReady = false

        fileprivate init(web: WKWebView, model: DouyinWebModel) {
            self.web = web
            self.model = model
        }

        func send(_ text: String, conversationID: String, title: String = "",
                  confirm: (() async -> Bool)? = nil) async -> (outcome: Outcome, confirmed: Bool) {
            let t0 = Date()
            if !imReady {
                imReady = await DYChatOpener.waitForIM(web, timeoutMS: 20000)
                if !imReady {
                    DYLiveModel.log("DDCHATWEB send not-sent why=im-not-ready ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
                    return (.notSent("im-not-ready"), false)
                }
            }
            let id = "conversation:" + conversationID
            let outcome = await DYChatWebSender.runAfterReady(web, id: id, title: title, text: text)
            DYLiveModel.log("DDCHATWEB send \(DYChatWebSender.label(outcome)) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            if case .notSent = outcome { return (outcome, false) }
            guard let confirm else { return (outcome, false) }
            let ok = await confirm()
            DYLiveModel.log("DDCHATWEB confirm ok=\(ok) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            return (outcome, ok)
        }

        fileprivate func teardown() {
            web.stopLoading()
            web.removeFromSuperview()
            _ = model
        }
    }

    /// 批次复用单张 /chat 网页发送多个目标；全部 confirm 完成后才拆除网页
    static func withSession(_ body: (Session) async -> Void) async -> String? {
        guard !busy else { return "busy" }
        guard let window = keyWindow() else { return "no-window" }
        busy = true
        defer { busy = false }
        // 等待登出拦截规则就绪，消除 /chat 首屏发 passport/web/logout 的竞态窗口
        await DYLogoutBlock.waitUntilReady(timeout: 1.5)
        let previous = DouyinWeb.chatWeb
        let model = DouyinWebModel()
        let web = DouyinWebContainer.instantiate(model: model, zoom: 1, start: URL(string: "https://www.douyin.com/chat")!)
        DouyinWeb.chatWeb = previous
        if holder.superview !== window { window.addSubview(holder) }
        web.frame = CGRect(origin: .zero, size: window.bounds.size)
        holder.addSubview(web)
        let session = Session(web: web, model: model)
        defer { session.teardown() }
        await body(session)
        return nil
    }

    /// 单条发送快捷入口（内部复用 withSession）
    static func send(_ text: String, conversationID: String, title: String = "",
                     confirm: (() async -> Bool)? = nil) async -> (outcome: Outcome, confirmed: Bool) {
        var result: (Outcome, Bool) = (.notSent("session-error"), false)
        if let err = await withSession({ session in
            result = await session.send(text, conversationID: conversationID, title: title, confirm: confirm)
        }) {
            return (.notSent(err), false)
        }
        return result
    }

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

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
    }
}
