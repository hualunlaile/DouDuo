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

        func send(_ text: String, conversationID: String,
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
            let outcome = await DYChatWebSender.runAfterReady(web, id: id, text: text)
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
    static func send(_ text: String, conversationID: String,
                     confirm: (() async -> Bool)? = nil) async -> (outcome: Outcome, confirmed: Bool) {
        var result: (Outcome, Bool) = (.notSent("session-error"), false)
        if let err = await withSession({ session in
            result = await session.send(text, conversationID: conversationID, confirm: confirm)
        }) {
            return (.notSent(err), false)
        }
        return result
    }

    private static func runAfterReady(_ web: WKWebView, id: String, text: String) async -> Outcome {
        let opened = (try? await web.callAsyncJavaScript(openJS, arguments: ["id": id], contentWorld: .page)) as? String ?? "js-error"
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

    /// 经网页 IM 的会话仓库切到这条会话，不在首屏时自动滚动 / 触发 loadMore 最多翻 3 页，再等官方输入框出来
    static let openJS = #"""
    const store = window.conversationStore;
    const cid = id.startsWith('conversation:') ? id.slice('conversation:'.length) : id;
    if (!store || typeof store.setCurConversation !== 'function') return 'no-store';
    let conv = null;
    let loadAttempts = 0;
    for (let i = 0; i < 40 && !conv; i++) {
      conv = store.conversationMap?.get?.(cid) || null;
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
    if (!conv) return 'not-in-list';
    store.setCurConversation(conv, 'click_conversation');
    const sel = '[class*="messageMsgInputinputRow"] [contenteditable]';
    for (let i = 0; i < 60 && !document.querySelector(sel); i++) await new Promise(r => setTimeout(r, 100));
    if (!document.querySelector(sel)) return 'no-editor';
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
