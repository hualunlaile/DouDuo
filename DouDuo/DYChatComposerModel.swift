import SwiftUI
import WebKit

@MainActor
final class DYChatComposerModel: ObservableObject {
    @Published private(set) var text = ""
    @Published private(set) var ready = false
    @Published private(set) var working = false
    @Published private(set) var error: String?
    @Published var isEditing = false
    /// 网页输入框发送成功（输入框已清空）后回调：原生聊天先放一条「发送中」占位并加快轮询
    var onSent: ((String) -> Void)?
    var onImageSent: (() -> Void)?
    /// 原生发文字：点发送立刻回调（界面先画「发送中」气泡），有结果再回调一次
    var onNativeStart: ((String, String) -> Void)?
    var onNativeResult: ((String, String, DYChatSendOutcome) -> Void)?
    /// 原生发送排队：连发几条按顺序一条条发，输入框不用等上一条
    private var nativeChain: Task<Void, Never>?
    /// 原生确定没发出去：下一次点发送改走网页输入框
    private var nativeBypassOnce = false
    /// 后台代发进行中（排队的文字正写进网页输入框发出）：此时不拿网页草稿覆盖本地正在打的字
    private var queuedSending = 0
    /// 网页输入框一直没连上时的兜底：另开一张看不见的私信网页代发（同续火花），参数（会话 id 不带前缀、文字）
    var detachedSend: ((String, String) async -> DYChatSendOutcome)?
    /// 等主私信网页连上的最长时间，超时改走兜底
    var webWaitLimit: Duration = .seconds(20)
    var canSend: Bool { ready && !deliveryUncertain && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var height: CGFloat = 44
    var bottomInset: CGFloat { isEditing ? 8 : 24 }

    private weak var web: WKWebView?
    private var conversationID = ""
    private var acknowledgedText = ""
    private var selection = NSRange(location: 0, length: 0)
    private var emojiSelection: NSRange?
    private var editRevision = 0
    private var accountScope = ""
    private var drafts: [String: (text: String, previous: String, uncertain: Bool)] = [:]
    private var deliveryUncertain = false

    func setAccountScope(_ scope: String) {
        guard scope != accountScope else { return }
        disconnect()
        drafts.removeAll()
        accountScope = scope
    }

    /// 手动重试连接时清理上次取消残留的瞬态 working 锁，不丢弃用户已在输入框打了一半的草稿文本
    func resetTransientLocks() {
        working = false
    }

    func disconnect() {
        if !conversationID.isEmpty, text != acknowledgedText || deliveryUncertain {
            drafts[conversationID] = (text, acknowledgedText, deliveryUncertain)
        }
        conversationID = ""
        web = nil
        text = ""
        acknowledgedText = ""
        ready = false
        error = nil
        selection = NSRange(location: 0, length: 0)
        emojiSelection = nil
        deliveryUncertain = false
        nativeBypassOnce = false
        editRevision += 1
    }

    /// 原生聊天打开时：不等后台网页切到这条会话，输入框立刻可用（网页连上后再补表情 / 图片等能力）。
    /// 发文字照旧走网页输入框，只是点发送后排队在后台等网页连上再发（见 sendQueued）。
    func attachNative(id: String) {
        guard id.hasPrefix("conversation:") else { return }
        if conversationID != id {
            disconnect()
            conversationID = id
        }
        guard !ready else { return }
        let draft = drafts.removeValue(forKey: id)
        acknowledgedText = draft?.previous ?? ""
        replaceLocalText(draft?.text ?? "")
        deliveryUncertain = draft?.uncertain ?? false
        if deliveryUncertain { error = "发送结果未确认，请先查看聊天记录。" }
        ready = true
        DYLiveModel.log("DDCHAT composer native-attach")
    }

    func refresh(web: WKWebView, id: String) async {
        if conversationID == id, self.web == nil, ready {
            // 原生先接上的输入框：网页到了只补上网页，不清掉已经打的字
            self.web = web
        } else if conversationID != id || self.web !== web {
            disconnect()
            conversationID = id
            self.web = web
        }
        guard !working, queuedSending == 0 else { return }
        let revision = editRevision
        guard let snapshot = try? await DYChatComposerBridge.read(web, id: id, height: height, bottom: bottomInset),
              !Task.isCancelled, conversationID == id, editRevision == revision, !working, queuedSending == 0 else { return }
        if !ready {
            let draft = drafts.removeValue(forKey: id)
            acknowledgedText = draft?.previous ?? snapshot.text
            replaceLocalText(draft?.text ?? snapshot.text)
            deliveryUncertain = draft?.uncertain ?? false
            if deliveryUncertain { error = "发送结果未确认，请先查看聊天记录。" }
            ready = true
        }
        if let emojiSelection, snapshot.text != acknowledgedText {
            self.emojiSelection = nil
            if text == acknowledgedText {
                replaceLocalText(snapshot.text)
                acknowledgedText = snapshot.text
            } else if snapshot.text.hasPrefix(acknowledgedText) {
                let inserted = String(snapshot.text.dropFirst(acknowledgedText.count))
                let nsText = text as NSString
                let start = max(0, min(emojiSelection.location, nsText.length))
                let length = max(0, min(emojiSelection.length, nsText.length - start))
                replaceLocalText(nsText.replacingCharacters(in: NSRange(location: start, length: length), with: inserted))
                acknowledgedText = snapshot.text
            }
        } else if !deliveryUncertain, text == acknowledgedText, snapshot.text != acknowledgedText {
            acknowledgedText = snapshot.text
            replaceLocalText(snapshot.text)
        }
    }

    func edit(text: String, selection: NSRange) {
        guard ready, !working else { return }
        self.selection = selection
        guard self.text != text else { return }
        self.text = text
        emojiSelection = nil
        editRevision += 1
        if !deliveryUncertain { error = nil }
    }

    func sendImage(_ image: DYCommentImageDraft) async -> Bool {
        guard !working, ready else { return false }
        guard let web else { error = "图片要等网页输入框连上才能发，请稍后再试。"; return false }
        working = true
        defer { working = false }
        let id = conversationID
        error = nil
        let mime = image.measured.format == "png" ? "image/png" : "image/jpeg"
        let result = await DYChatComposerBridge.sendImage(web, id: id, data: image.data, fileName: image.fileName, mime: mime)
        DYLiveModel.log("DDCHAT image send=\(result.rawValue) bytes=\(image.data.count)")
        guard conversationID == id else { return false }
        switch result {
        case .sent:
            onImageSent?()
            return true
        case .sendUnconfirmed:
            error = "图片发送结果未确认，请先查看聊天记录。"
            onImageSent?()
            return false
        case .conversationChanged:
            return false
        case .uploadUnavailable, .modalUnavailable:
            error = "图片没发出去，请重试。"
            return false
        }
    }

    func insert(_ token: String) {
        guard ready, !working else { return }
        let ns = text as NSString
        let start = max(0, min(selection.location, ns.length))
        let length = max(0, min(selection.length, ns.length - start))
        text = ns.replacingCharacters(in: NSRange(location: start, length: length), with: token)
        selection = NSRange(location: start + (token as NSString).length, length: 0)
        emojiSelection = nil
        editRevision += 1
        if !deliveryUncertain { error = nil }
    }

    func deleteBackward() {
        guard ready, !working else { return }
        let ns = text as NSString
        let end = min(selection.location + selection.length, ns.length)
        var start = selection.length > 0 ? min(selection.location, ns.length) : end
        if selection.length == 0, end > 0 {
            let head = ns.substring(to: end)
            if head.hasSuffix("]"), let open = head.range(of: "[", options: .backwards),
               head.distance(from: open.lowerBound, to: head.endIndex) <= 14,
               DYEmojiStore.shared.images[String(head[open.lowerBound...])] != nil {
                start = (String(head[..<open.lowerBound]) as NSString).length
            } else {
                start = ns.rangeOfComposedCharacterSequence(at: end - 1).location
            }
        }
        guard start < end else { return }
        text = ns.replacingCharacters(in: NSRange(location: start, length: end - start), with: "")
        selection = NSRange(location: start, length: 0)
        emojiSelection = nil
        editRevision += 1
    }

    private func replaceLocalText(_ text: String) {
        self.text = text
        selection = NSRange(location: (text as NSString).length, length: 0)
        editRevision += 1
    }

    func isConnected(to id: String?) -> Bool { ready && id == conversationID }

    func copyAndRecover() async {
        guard let web, !working else { return }
        let id = conversationID
        let revision = editRevision
        UIPasteboard.general.string = text
        guard let snapshot = try? await DYChatComposerBridge.read(web, id: id, height: height, bottom: bottomInset),
              conversationID == id, self.web === web, revision == editRevision, !working else { return }
        replaceLocalText(snapshot.text)
        acknowledgedText = snapshot.text
        deliveryUncertain = false
        error = nil
    }

    /// 原生直发私信（imapi），不经过网页输入框：
    /// 点发送立刻清空输入框、气泡先上屏，请求在后台排队发；
    /// 成功气泡转正；确定没发出去就撤掉气泡、把字放回输入框，下次改走网页；结果不明只标出来，绝不自动重发。
    private func sendNativeOptimistic() {
        let id = conversationID
        let scope = accountScope
        let draft = text
        let convID = String(id.dropFirst("conversation:".count))
        let clientID = UUID().uuidString.lowercased()
        error = nil
        replaceLocalText("")
        onNativeStart?(draft, clientID)
        DYLiveModel.log("DDCHAT send via=native optimistic len=\(draft.count)")
        let previousSend = nativeChain
        nativeChain = Task { [weak self] in
            await previousSend?.value
            let t0 = Date()
            let outcome: DYChatSendOutcome
            var why = ""
            do {
                _ = try await DYNativeIM.shared.sendTextReceipt(draft, to: convID, clientID: clientID)
                outcome = .sent
            } catch DYIMError.unconfirmed {
                outcome = .unconfirmed
            } catch DYIMError.rejected(let r) {
                outcome = .failed; why = "rejected " + r
            } catch {
                outcome = .failed; why = "not-sent \(error)"
            }
            guard let self else { return }
            DYLiveModel.log("DDCHAT send via=native \(outcome) ms=\(Int(Date().timeIntervalSince(t0) * 1000)) \(why)")
            self.onNativeResult?(convID, clientID, outcome)
            guard self.conversationID == id, self.accountScope == scope else { return }
            switch outcome {
            case .sent:
                if let web = self.web, !self.acknowledgedText.isEmpty {
                    _ = try? await DYChatComposerBridge.edit(web, id: id, previous: self.acknowledgedText, text: "")
                    self.acknowledgedText = ""
                }
            case .unconfirmed:
                self.deliveryUncertain = true
                self.error = "发送结果未确认，请先查看聊天记录。"
            case .failed:
                if self.text.isEmpty { self.replaceLocalText(draft) }
                if why.hasPrefix("rejected") {
                    self.error = "抖音没有接受这条消息，可能被对方设置或平台限制拦截。"
                } else {
                    self.nativeBypassOnce = true
                    self.error = "没发出去，再点一次发送会改用网页发。"
                }
            }
        }
    }

    /// 发文字跟转发视频一个思路：点发送立刻清空输入框、气泡先上屏，真正的发送在后台排队做——
    /// 等主私信网页连上这条会话，把字写进官方输入框再点官方发送；等不到就另开一张后台网页代发。
    /// 只发一次：没发出去把字放回输入框，结果不明标出来，绝不自动重发。
    private func sendQueued() {
        let id = conversationID
        let scope = accountScope
        let draft = text
        let convID = String(id.dropFirst("conversation:".count))
        let clientID = "local-" + UUID().uuidString.lowercased()
        error = nil
        replaceLocalText("")
        onNativeStart?(draft, clientID)
        DYLiveModel.log("DDCHAT send via=queue len=\(draft.count) web=\(web != nil)")
        let previousSend = nativeChain
        nativeChain = Task { [weak self] in
            await previousSend?.value
            guard let self else { return }
            let t0 = Date()
            // 等主私信网页接上这条会话（打开聊天时 attachComposer 在后台切网页）
            let deadline = ContinuousClock.now + self.webWaitLimit
            while self.web == nil, self.conversationID == id, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(150))
            }
            var outcome: DYChatSendOutcome
            var via = "web"
            if let web = self.web, self.conversationID == id, self.accountScope == scope {
                self.queuedSending += 1
                outcome = await self.sendThroughWeb(web, id: id, draft: draft)
                self.queuedSending -= 1
                // 连发节拍保护：给官方 ProseMirror/Slate 编辑器 280ms 结算窗口，避免下一条文字粘连
                try? await Task.sleep(for: .milliseconds(280))
            } else if let detached = self.detachedSend, self.accountScope == scope {
                via = "detached"
                outcome = await detached(convID, draft)
            } else {
                via = "none"
                outcome = .failed
            }
            DYLiveModel.log("DDCHAT send via=queue-\(via) \(outcome) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            self.onNativeResult?(convID, clientID, outcome)
            guard self.conversationID == id, self.accountScope == scope else { return }
            switch outcome {
            case .sent: break
            case .unconfirmed:
                self.deliveryUncertain = true
                self.error = "发送结果未确认，请先查看聊天记录。"
            case .failed:
                if self.text.isEmpty { self.replaceLocalText(draft) }
                self.error = "没发出去，请再点一次发送。"
            }
        }
    }

    /// 主私信网页的官方输入框代发一条：写草稿 → 点官方发送 → 输入框清空算网页已提交
    private func sendThroughWeb(_ web: WKWebView, id: String, draft: String) async -> DYChatSendOutcome {
        // 以网页当前草稿为准（刚连上时本地还没同步过网页里残留的字）
        let current = (try? await DYChatComposerBridge.read(web, id: id, height: height, bottom: bottomInset))?.text ?? acknowledgedText
        do {
            _ = try await DYChatComposerBridge.edit(web, id: id, previous: current, text: draft)
        } catch {
            return .failed
        }
        acknowledgedText = draft
        do {
            let result = try await DYChatComposerBridge.act(web, id: id, action: .send, expected: draft,
                                                           selection: NSRange(location: (draft as NSString).length, length: 0))
            acknowledgedText = result.text
            return result.text.isEmpty ? .sent : .unconfirmed
        } catch {
            if (error as? DYChatComposerBridge.EditFailure) == .sendUnavailable { return .failed }
            return .unconfirmed
        }
    }

    func perform(_ action: DYChatComposerBridge.Action) async {
        guard !working, ready, action != .send || canSend else { return }
        if action == .send, DYNativeSwitch.imText.on, conversationID.hasPrefix("conversation:"), !nativeBypassOnce {
            sendNativeOptimistic()
            return
        }
        if action == .send, conversationID.hasPrefix("conversation:") {
            sendQueued()
            return
        }
        guard queuedSending == 0 else { error = "上一条还在发送，请稍等。"; return }
        nativeBypassOnce = false
        working = true
        defer { working = false }
        let id = conversationID
        let scope = accountScope
        let draft = text
        let previous = acknowledgedText
        error = nil
        guard let web else {
            error = action == .send ? "没发出去，网页输入框还没连上，请稍后再点发送。" : "网页输入框还没连上，请稍后再试。"
            return
        }
        if action == .send {
            do {
                _ = try await DYChatComposerBridge.edit(web, id: id, previous: previous, text: draft)
                guard conversationID == id, self.web === web, accountScope == scope, !Task.isCancelled else { return }
                acknowledgedText = draft
            } catch {
                guard conversationID == id, self.web === web, accountScope == scope else { return }
                #if DEBUG
                let failure = error as? DYChatComposerBridge.EditFailure ?? .bridgeUnavailable
                DYLiveModel.log("DDCHAT_DRAFT_SYNC \(failure.rawValue)")
                #endif
                self.error = "草稿未同步，请再次点发送。"
                return
            }
        }
        let hasLocalDraft = text != acknowledgedText
        let webSelection = action == .emoji && hasLocalDraft
            ? NSRange(location: (acknowledgedText as NSString).length, length: 0) : selection
        do {
            let result = try await DYChatComposerBridge.act(web, id: id, action: action,
                expected: acknowledgedText, selection: webSelection)
            guard conversationID == id, self.web === web, accountScope == scope else { return }
            if action == .emoji { emojiSelection = selection }
            if action == .send {
                acknowledgedText = result.text
                replaceLocalText(result.text)
                if result.text.isEmpty { onSent?(draft) }
            }
        } catch {
            guard conversationID == id, self.web === web, accountScope == scope else { return }
            if action == .send, (error as? DYChatComposerBridge.EditFailure) != .sendUnavailable {
                deliveryUncertain = true
                self.error = "发送结果未确认，请先查看聊天记录。"
            } else {
                self.error = action == .send ? "暂时无法发送，请再次点发送。" : "操作未完成，请重试。"
            }
        }
    }
}
