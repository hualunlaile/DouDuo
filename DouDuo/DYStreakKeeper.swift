import Foundation
import SwiftUI
import UIKit

/// 一个「每天要续火花」的会话。只存会话 id（imapi 里的原值，不带 `conversation:` 前缀）和当时的名字，
/// 名字只用于设置页显示，改了名也不影响发送——发送永远按 id 找会话。
struct DYStreakTarget: Codable, Identifiable, Equatable {
    let id: String
    var name: String
}

/// 每日自动续火花（v17）。
///
/// 规则：对设置页里选中的每个会话，每天发一条，且必须是「服务端有这条 + 对方看得到」才算成功。
///
/// 关键设计不变量：
/// - 不在 `loadConversations()` 之前用内存 `selfUID > 0` 提前拦截（冷启动 `selfUID` 初值为 0，必须先拉会话填充）；
/// - 退避状态按 `conversationID` 独立隔离，单个目标失败/陌生人受限绝不连坐其余目标；
/// - 发送前用 `recentMessages` 筛出真正待发的目标，若今日均已聊过则 0 次启动后台网页；
/// - 多目标同批复用一张 `/chat` 后台网页（屏内 1×1 防 WebKit 节流），全部 `deliveryState` 回查完成后统一拆除。
@MainActor
final class DYStreakKeeper: ObservableObject {
    static let shared = DYStreakKeeper()

    private enum Keys {
        static let enabled = "douduo_streak_auto_v2"
        static let text = "douduo_streak_text_v2"
        static let targets = "douduo_streak_targets_v2"
        static let target = "douduo_streak_target_v2"
        static let done = "douduo_streak_done_v2"
        static let legacyTargets = "douduo_streak_targets_v1"
        static let legacyText = "douduo_streak_text_v1"
    }

    private struct TargetBackoff {
        var failures: Int = 0
        var unconfirmed: Int = 0
        var retryAt: Date? = nil
        var lastStatus: String = ""
    }

    private struct PendingSend {
        let target: DYStreakTarget
        let conversation: DYIMConversation
        let baseline: DYIMMessageBaseline
    }

    static let defaultText = "打个卡"
    /// 单目标失败退避：30s / 2min / 10min。三步走完当天不再自动重试，回前台/手动仍可再试。
    static let retryBackoff: [TimeInterval] = [30, 120, 600]

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        return f
    }()

    @Published private(set) var enabled: Bool
    @Published var text: String { didSet { defaults.set(text, forKey: Keys.text) } }
    /// 多选：设置页里选中的会话（可多个），逐个独立幂等发送
    @Published private(set) var targets: [DYStreakTarget] = []
    /// 设置页里可选的会话（读接口现拉，缓存只用来兜名字）
    @Published private(set) var choices: [DYStreakTarget] = []
    @Published private(set) var running = false
    /// 最近一次执行的结果，给设置页看（不落盘）
    @Published private(set) var lastResult: String?

    private let defaults = UserDefaults.standard
    /// 零点定时器。App 进后台就取消，回前台按「下一次设定时刻」重排。
    private var scheduled: Task<Void, Never>?
    /// 失败退避的唤醒定时器（对准所有待重试目标中最早的 `retryAt`）。
    private var retryTask: Task<Void, Never>?
    /// 登录态恢复 / 登录完成后的防抖触发任务。
    private var authTriggerTask: Task<Void, Never>?
    /// 勾选新目标后的 1 秒防抖补发任务 + 正在跑批次时的尾随补跑标志。
    private var selectCatchUpTask: Task<Void, Never>?
    private var needsCatchUpPass = false
    /// 服务端已返回 KICK / sessionRejected 时熔断自动续火花，保护账号不再被重复请求恶化风控；重新登录后自动解除
    private var sessionInvalidated = false
    /// 按 `conversationID` 隔离的退避表；跨天（`rollover()`）或手动「立即续一次」清空。
    private var backoffs: [String: TargetBackoff] = [:]
    private var day = ""
    /// 冷启动只补做一次，避免每个视图重建都触发
    private var bootstrapped = false

    private init() {
        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? false
        text = defaults.string(forKey: Keys.text)
            ?? defaults.string(forKey: Keys.legacyText)
            ?? Self.defaultText
        if let data = defaults.data(forKey: Keys.targets),
           let stored = try? JSONDecoder().decode([DYStreakTarget].self, from: data) {
            targets = stored
        } else {
            targets = []
        }
        if targets.isEmpty, let data = defaults.data(forKey: Keys.target),
           let single = try? JSONDecoder().decode(DYStreakTarget.self, from: data) {
            targets = [single]
            if let encoded = try? JSONEncoder().encode(targets) { defaults.set(encoded, forKey: Keys.targets) }
        }
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: Keys.enabled)
        if value {
            scheduleNextRun()
            Task { @MainActor in await self.tick(reason: "toggle-on") }
        } else {
            cancelNextRun()
            retryTask?.cancel(); retryTask = nil
        }
    }

    // MARK: - 选中的会话

    func isSelected(_ conversationID: String) -> Bool {
        targets.contains { $0.id == conversationID }
    }

    /// 点同一个＝取消，点别的＝加入。多选：对选中的多个会话都自动续火花；开关开着时新增目标防抖 1 秒立即补发一次。
    func select(_ choice: DYStreakTarget) {
        let wasSelected = isSelected(choice.id)
        if let idx = targets.firstIndex(where: { $0.id == choice.id }) {
            let removed = targets.remove(at: idx)
            backoffs.removeValue(forKey: removed.id)
        } else {
            targets.append(choice)
        }
        if let data = try? JSONEncoder().encode(targets) {
            defaults.set(data, forKey: Keys.targets)
        } else {
            defaults.removeObject(forKey: Keys.targets)
        }
        scheduleNextRun()
        if enabled, !wasSelected, isSelected(choice.id), !hasSucceeded(choice.id) {
            scheduleImmediateCatchUp()
        }
    }

    private func scheduleImmediateCatchUp() {
        selectCatchUpTask?.cancel()
        selectCatchUpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, self.enabled else { return }
            if self.running {
                self.needsCatchUpPass = true
                return
            }
            await self.tick(reason: "target-added")
        }
    }

    /// 会话候选：优先现拉私信列表（不依赖「信息页打开过」），失败再退本地缓存。
    func loadChoices() async {
        var cached: [DYStreakTarget] = []
        var names: [String: String] = [:]
        for row in DYMessageCache.shared.snapshot.conversations where row.kind == 1 || row.kind == 2 {
            let id = Self.rawID(row.id)
            names[id] = row.name
            cached.append(DYStreakTarget(id: id, name: row.name))
        }
        do {
            if DYNativeIM.shared.selfUID == 0 { DYNativeCookies.invalidate() }
            let list = try await DYNativeIM.shared.loadConversations(maxPages: 3)
            var seen = Set<String>()
            let live = list.filter { ($0.type == 1 || $0.type == 2) && seen.insert($0.id).inserted }.map { c in
                DYStreakTarget(id: c.id, name: c.name.isEmpty ? (names[c.id] ?? "会话 \(c.id.suffix(6))") : c.name)
            }
            choices = live.isEmpty ? cached : live
            DYLiveModel.log("DDSTREAK reason=choices live=\(live.count) cached=\(cached.count)")
        } catch {
            choices = cached
            DYLiveModel.log("DDSTREAK reason=fail stage=choices cached=\(cached.count) err=\(error.localizedDescription)")
        }
        for i in targets.indices {
            if let hit = choices.first(where: { $0.id == targets[i].id }), hit.name != targets[i].name {
                targets[i] = hit
            }
        }
        if let data = try? JSONEncoder().encode(targets) { defaults.set(data, forKey: Keys.targets) }
    }

    /// 缓存里的行 id 带 `conversation:` 前缀，imapi 的会话 id 不带
    static func rawID(_ id: String) -> String {
        id.hasPrefix("conversation:") ? String(id.dropFirst("conversation:".count)) : id
    }

    // MARK: - 定时与补发

    /// 排下一次零点（00:00:03）。App 进后台时 Task 会被冻结，所以进后台取消、回前台重排。
    func scheduleNextRun() {
        guard enabled else { return }
        scheduled?.cancel()
        scheduled = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let now = Date()
                let when = DateComponents(hour: 0, minute: 0, second: 3)
                guard let next = Calendar.current.nextDate(after: now, matching: when,
                                                           matchingPolicy: .nextTime) else { return }
                try? await Task.sleep(for: .seconds(max(1, next.timeIntervalSince(now))))
                guard !Task.isCancelled else { return }
                await self.tick(reason: "midnight")
            }
        }
    }

    func cancelNextRun() {
        scheduled?.cancel()
        scheduled = nil
    }

    /// 冷启动补做。SwiftUI 的 scenePhase 一开始就是 .active 时不会走 onChange。
    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        scheduleNextRun()
        // 等冷启动认证恢复栅栏与 WebKit Cookie 挂载就绪
        await DYSessionWatch.shared.waitUntilBootstrapped()
        try? await Task.sleep(for: .seconds(1))
        await tick(reason: "launch")
    }

    /// Keychain 恢复或登录成功后防抖补发一次（解决冷启动恢复慢于 bootstrap 的竞态，并解除失效熔断）
    func notifyAuthReady() {
        sessionInvalidated = false
        guard enabled, !targets.isEmpty else { return }
        authTriggerTask?.cancel()
        authTriggerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, !Task.isCancelled else { return }
            await self.tick(reason: "auth-ready")
        }
    }

    /// 能发消息的凭证：原生票据或网页登录会话（sessionid / sessionid_ss）。
    private func hasSendCredential() async -> Bool {
        if DYNativeTicket.hasTicket { return true }
        if await DYLoginState.hasSession() { return true }
        DYNativeCookies.invalidate()
        return await DYNativeCookies.loggedIn()
    }

    /// 启动 / 回前台 / 零点 / 退避到点 / 登录后 都走这里。
    func tick(reason: String = "auto") async {
        guard enabled else {
            DYLiveModel.log("DDSTREAK reason=skip-off why=\(reason)")
            return
        }
        guard !targets.isEmpty else {
            DYLiveModel.log("DDSTREAK reason=skip-no-target why=\(reason)")
            return
        }
        if await DYSessionWatch.shared.currentIsRevoked() {
            DYLiveModel.log("DDSTREAK reason=skip-revoked why=\(reason)")
            return
        }
        guard !running else { return }
        guard !sessionInvalidated else {
            DYLiveModel.log("DDSTREAK reason=skip-session-invalidated why=\(reason)")
            return
        }
        guard UIApplication.shared.applicationState == .active else {
            DYLiveModel.log("DDSTREAK reason=skip-background why=\(reason)")
            return
        }
        guard DYNative.enabled else {
            lastResult = "需要打开原生私信"
            DYLiveModel.log("DDSTREAK reason=skip-native-off why=\(reason)")
            return
        }
        guard await hasSendCredential() else {
            lastResult = "需要先登录"
            DYLiveModel.log("DDSTREAK reason=skip-no-session why=\(reason)")
            return
        }
        rollover()
        await executeBatch(reason: reason, manual: false)
    }

    /// 设置页「立即续一次」。清空单目标退避，但仍遵守「今天对方已可见就不重复发」。
    func runNow() async {
        guard !running else { return }
        guard !targets.isEmpty else { lastResult = "还没有选择会话"; return }
        guard DYNative.enabled else { lastResult = "需要打开原生私信"; return }
        guard await hasSendCredential() else { lastResult = "需要先登录"; return }
        if await DYSessionWatch.shared.currentIsRevoked() { lastResult = "抖音登录已失效，请重新登录"; return }
        rollover()
        sessionInvalidated = false
        backoffs.removeAll()
        retryTask?.cancel(); retryTask = nil
        await executeBatch(reason: "manual", manual: true)
    }

    private func tripSessionCircuitBreaker(_ reasonText: String) {
        sessionInvalidated = true
        retryTask?.cancel(); retryTask = nil
        authTriggerTask?.cancel(); authTriggerTask = nil
        selectCatchUpTask?.cancel(); selectCatchUpTask = nil
        needsCatchUpPass = false
        lastResult = "抖音登录会话已失效，已暂停自动续火花以保护账号，请前往设置退出并重新登录（\(reasonText)）"
        DYLiveModel.log("DDSTREAK reason=circuit-breaker-open why=\(reasonText)")
    }

    /// 一次批次仅拉取 1 次会话列表（同步初始化 `selfUID`），筛出真正需要发送的目标后复用单张后台 `/chat` 网页发送。
    private func executeBatch(reason: String, manual: Bool) async {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { lastResult = "先填要发的内容"; return }

        running = true
        defer {
            running = false
            if needsCatchUpPass && enabled {
                needsCatchUpPass = false
                scheduleImmediateCatchUp()
            }
        }

        // 先拉一次会话列表，由服务端响应自动填充 DYNativeIM.shared.selfUID（彻底消除冷启动 selfUID==0 死锁）
        let byID: [String: DYIMConversation]
        do {
            byID = try await prepareConversations()
        } catch let imErr as DYIMError where imErr.isAuthFatal {
            // 经过 WebKit 强刷与 WebView XHR 兜底仍被服务端明确拒绝：立即熔断，停止后续重试保护账号
            tripSessionCircuitBreaker(imErr.localizedDescription)
            return
        } catch {
            DYLiveModel.log("DDSTREAK reason=fail stage=prepare why=\(error.localizedDescription)")
            for t in targets where !hasSucceeded(t.id) {
                recordBackoff(for: t, why: "list \(error.localizedDescription)")
            }
            updateSummary(singleFallback: "读取会话失败：\(error.localizedDescription)")
            scheduleNextRetry()
            return
        }

        let me = DYNativeIM.shared.selfUID
        guard me > 0 else {
            lastResult = "需要先登录"
            DYLiveModel.log("DDSTREAK reason=skip-uid-0-after-load why=\(reason)")
            return
        }

        let now = Date()
        let todayStart = Calendar.current.startOfDay(for: now).timeIntervalSince1970 * 1000
        var toSend: [PendingSend] = []
        var singleDetail: String?

        for t in targets {
            let conv = t.id.suffix(6)
            if !manual && hasSucceeded(t.id) {
                DYLiveModel.log("DDSTREAK reason=skip-done conv=\(conv) \(idKey(t.id))")
                continue
            }
            if !manual, let at = backoffs[t.id]?.retryAt, now < at {
                DYLiveModel.log("DDSTREAK reason=skip-backoff conv=\(conv) wait=\(Int(at.timeIntervalSinceNow))")
                continue
            }
            guard let c = byID[t.id], c.type == 1 || c.type == 2 else {
                recordBackoff(for: t, why: "not-in-list")
                singleDetail = backoffs[t.id]?.lastStatus
                continue
            }
            // 陌生人「待回复」会话：仅推迟该目标 2 小时，不阻塞其他正常好友
            if c.type == 1, c.mode != 0, c.onlySystem {
                DYLiveModel.log("DDSTREAK reason=skip-pending-stranger conv=\(conv) mode=\(c.mode)")
                var st = backoffs[t.id] ?? TargetBackoff()
                st.retryAt = now.addingTimeInterval(2 * 3600)
                st.lastStatus = "对方还没回过消息，暂不发（避免落进消息请求箱）"
                backoffs[t.id] = st
                singleDetail = st.lastStatus
                continue
            }
            let peer = c.type == 2 ? 0 : (c.peerUID > 0 ? c.peerUID : DYNativeIM.shared.peer(of: c.id))
            if c.type == 1, peer == 0 {
                recordBackoff(for: t, why: "peer-unknown")
                singleDetail = backoffs[t.id]?.lastStatus
                continue
            }
            // 快路径：initSync 下发的最后一条消息已证明今天发过且对方可见，直接免打一次 recentMessages
            if let last = c.last, last.sender == me, Double(last.createdMS) >= todayStart,
               !last.isSystem, last.status == 0, last.visible(to: peer) {
                markSucceeded(t.id)
                backoffs.removeValue(forKey: t.id)
                singleDetail = "今天已经发过，对方可见（不重复发）"
                DYLiveModel.log("DDSTREAK reason=skip-already-chatted-fast conv=\(conv) \(idKey(t.id))")
                continue
            }
            let recent: [DYIMMessage]
            do {
                recent = try await DYNativeIM.shared.recentMessages(c, limit: 20)
            } catch let imErr as DYIMError where imErr.isAuthFatal {
                tripSessionCircuitBreaker(imErr.localizedDescription)
                return
            } catch {
                recordBackoff(for: t, why: "recent \(error.localizedDescription)")
                singleDetail = backoffs[t.id]?.lastStatus
                continue
            }
            let mineToday = recent.filter { $0.sender == me && Double($0.createdMS) >= todayStart && !$0.isSystem }
            if mineToday.contains(where: { $0.status == 0 && $0.visible(to: peer) }) {
                markSucceeded(t.id)
                backoffs.removeValue(forKey: t.id)
                singleDetail = "今天已经发过，对方可见（不重复发）"
                DYLiveModel.log("DDSTREAK reason=skip-already-chatted conv=\(conv) visible=peer n=\(mineToday.count) \(idKey(t.id))")
                continue
            }
            if !mineToday.isEmpty {
                DYLiveModel.log("DDSTREAK reason=phantom conv=\(conv) n=\(mineToday.count) status=\(mineToday.map { String($0.status) }.joined(separator: ","))")
            }
            let baseline = DYIMMessageBaseline(serverIDs: Set(recent.map(\.serverID)),
                                               clientIDs: Set(recent.map(\.clientID).filter { !$0.isEmpty }))
            toSend.append(PendingSend(target: t, conversation: c, baseline: baseline))
        }

        // 所有目标今日均已完成或暂缓时，零 WebView 借用直接结束
        if !toSend.isEmpty {
            let sessionErr = await DYChatWebSender.withSession { session in
                for (idx, item) in toSend.enumerated() {
                    guard !self.sessionInvalidated else { break }
                    if idx > 0 {
                        // 多目标之间随机 3.5~6.0 秒自然间隔，避免机械连发触发风控
                        let gap = Double.random(in: 3.5...6.0)
                        try? await Task.sleep(for: .seconds(gap))
                    }
                    let conv = item.target.id.suffix(6)
                    DYLiveModel.log("DDSTREAK reason=begin conv=\(conv) why=\(reason) len=\(body.count)")
                    let sentAt = UInt64(Date().timeIntervalSince1970 * 1000)
                    var state: DYIMDelivery = .missing
                    // 首选零网络请求网页 IM 内存态确认；仅内存未确认时低频回查最多 2 次（间隔 3 秒）
                    let (outcome, confirmed) = await session.send(body, conversationID: item.conversation.id,
                                                                  title: item.target.name, sentAtMS: sentAt) {
                        state = await DYNativeIM.shared.deliveryState(item.conversation, clientID: "", text: body,
                                                                      since: sentAt, baseline: item.baseline,
                                                                      attempts: 2, intervalMS: 3000)
                        return state == .delivered
                    }
                    if confirmed { state = .delivered }
                    switch outcome {
                    case .notSent(let why):
                        if why == "web-logged-out" {
                            self.tripSessionCircuitBreaker("网页私信已退出登录")
                            return
                        }
                        self.recordBackoff(for: item.target, why: "web \(why)")
                        singleDetail = self.backoffs[item.target.id]?.lastStatus
                        continue
                    case .unconfirmed(let why):
                        DYLiveModel.log("DDSTREAK reason=web-unconfirmed conv=\(conv) why=\(why)")
                    case .submitted:
                        DYLiveModel.log("DDSTREAK reason=submitted conv=\(conv) via=web")
                    }

                    if state == .delivered {
                        self.markSucceeded(item.target.id)
                        self.backoffs.removeValue(forKey: item.target.id)
                        singleDetail = "已送达（对方可见）"
                        DYLiveModel.log("DDSTREAK reason=delivered conv=\(conv) via=web \(self.idKey(item.target.id))")
                    } else if case .unconfirmed = outcome, state == .missing {
                        // 首次 unconfirmed 仅对该目标延迟 15 分钟复查（下一轮发送前会先查 recentMessages 防止重复发）；
                        // 同一目标当日连续 2 次才停止到明天零点
                        var st = self.backoffs[item.target.id] ?? TargetBackoff()
                        st.unconfirmed += 1
                        if st.unconfirmed >= 2 {
                            st.retryAt = Calendar.current.startOfDay(for: Date()).addingTimeInterval(24 * 3600)
                            st.lastStatus = "发送结果多次未确认（今天不再自动重发，请到聊天里看一下）"
                            DYLiveModel.log("DDSTREAK reason=unconfirmed-stop conv=\(conv)")
                        } else {
                            st.retryAt = Date().addingTimeInterval(15 * 60)
                            st.lastStatus = "发送结果待确认，15 分钟后复查（避免重复发）"
                            DYLiveModel.log("DDSTREAK reason=unconfirmed-defer conv=\(conv) next=900s")
                        }
                        self.backoffs[item.target.id] = st
                        singleDetail = st.lastStatus
                    } else {
                        let why = state.rawValue
                        self.recordBackoff(for: item.target, why: why)
                        if state == .held {
                            self.backoffs[item.target.id]?.lastStatus = "对方暂时看不到这条（审核/仅自己可见）"
                        }
                        singleDetail = self.backoffs[item.target.id]?.lastStatus
                    }
                }
            }
            if sessionInvalidated { return }
            if let sessionErr {
                if sessionErr == "messages-visible" {
                    singleDetail = manual ? "请先退出聊天界面后再点「立即续一次」" : "聊天页使用中，稍后自动补做"
                    if !manual {
                        for item in toSend {
                            var st = backoffs[item.target.id] ?? TargetBackoff()
                            st.retryAt = Date().addingTimeInterval(60)
                            st.lastStatus = singleDetail ?? ""
                            backoffs[item.target.id] = st
                        }
                    }
                } else {
                    for item in toSend {
                        recordBackoff(for: item.target, why: "web \(sessionErr)")
                        singleDetail = backoffs[item.target.id]?.lastStatus
                    }
                }
            }
        }

        updateSummary(singleFallback: singleDetail)
        scheduleNextRetry()
    }

    private func prepareConversations() async throws -> [String: DYIMConversation] {
        if DYNativeIM.shared.selfUID == 0 {
            DYNativeCookies.invalidate()
        }
        let list = try await DYNativeIM.shared.loadConversations(maxPages: 2)
        if DYNativeIM.shared.selfUID == 0,
           let raw = DYAccountStore.shared.currentID,
           let fallbackUID = UInt64(raw), fallbackUID > 0 {
            DYNativeIM.shared.setFallbackSelfUID(fallbackUID)
        }
        return Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func updateSummary(singleFallback: String?) {
        if targets.count == 1 {
            if let singleFallback, !singleFallback.isEmpty {
                lastResult = singleFallback
            } else if let only = targets.first, hasSucceeded(only.id) {
                lastResult = "今天已完成续火花"
            }
            return
        }
        let total = targets.count
        let done = targets.filter { hasSucceeded($0.id) }.count
        if done == total {
            lastResult = "今日已续 \(done)/\(total)"
        } else {
            let pending = total - done
            let hint = targets.compactMap { backoffs[$0.id]?.lastStatus }.first { !$0.isEmpty }
            lastResult = hint.map { "已续 \(done)/\(total)（\(pending) 个待处理：\($0)）" } ?? "已续 \(done)/\(total)（\(pending) 个待重试）"
        }
    }

    // MARK: - 幂等与单目标退避

    /// 幂等键：账号 uid + 会话 id + 本地日期。只有确认送达（或确认对方已可见）才写。
    private func idKey(_ conversationID: String) -> String {
        "uid:\(DYNativeIM.shared.selfUID)|\(conversationID)|\(dayString())"
    }

    private func dayString(_ date: Date = Date()) -> String {
        Self.dayFormatter.string(from: date)
    }

    private func doneMap() -> [String: Any] {
        defaults.dictionary(forKey: Keys.done) ?? [:]
    }

    private func hasSucceeded(_ conversationID: String) -> Bool {
        guard DYNativeIM.shared.selfUID > 0 else { return false }
        return doneMap()[idKey(conversationID)] != nil
    }

    private func markSucceeded(_ conversationID: String) {
        var map = doneMap()
        map[idKey(conversationID)] = Date().timeIntervalSince1970
        let cutoff = dayString(Date().addingTimeInterval(-8 * 24 * 3600))
        var kept: [String: Any] = [:]
        for (key, value) in map {
            let parts = key.split(separator: "|")
            if parts.count < 3 || String(parts[2]) >= cutoff { kept[key] = value }
        }
        defaults.set(kept, forKey: Keys.done)
    }

    /// 换天：所有单目标失败计数/退避清零
    private func rollover() {
        let now = dayString()
        if now != day {
            day = now
            backoffs.removeAll()
            retryTask?.cancel()
            retryTask = nil
        }
    }

    private func recordBackoff(for t: DYStreakTarget, why: String) {
        var st = backoffs[t.id] ?? TargetBackoff()
        st.failures += 1
        let conv = t.id.suffix(6)
        if st.failures > Self.retryBackoff.count {
            st.retryAt = Calendar.current.startOfDay(for: Date()).addingTimeInterval(24 * 3600)
            st.lastStatus = "没发出去：今天不再自动重试（\(why)）"
            DYLiveModel.log("DDSTREAK reason=fail conv=\(conv) stop=1 why=\(why) attempts=\(st.failures)")
        } else {
            let delay = Self.retryBackoff[st.failures - 1]
            st.retryAt = Date().addingTimeInterval(delay)
            st.lastStatus = "未确认送达，\(Int(delay)) 秒后重试（\(why)）"
            DYLiveModel.log("DDSTREAK reason=fail conv=\(conv) why=\(why) attempt=\(st.failures) next=\(Int(delay))s")
        }
        backoffs[t.id] = st
    }

    /// 找出所有未完成目标中最早的 `retryAt`，仅维护 1 个唤醒定时器
    private func scheduleNextRetry() {
        retryTask?.cancel()
        retryTask = nil
        guard enabled else { return }
        let now = Date()
        let tomorrow = Calendar.current.startOfDay(for: now).addingTimeInterval(24 * 3600)
        let earliest = targets
            .filter { !hasSucceeded($0.id) }
            .compactMap { backoffs[$0.id]?.retryAt }
            .filter { $0 < tomorrow }
            .min()
        guard let earliest else { return }
        let delay = max(1, earliest.timeIntervalSince(now))
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            await self.tick(reason: "retry")
        }
    }
}
