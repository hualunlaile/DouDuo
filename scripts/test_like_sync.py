#!/usr/bin/env python3
"""Verify production Swift digg evaluation, DouyinBridge.digg state machine,
and DYLikeSyncState reconciliation + UI wiring across feed modes.
"""
import pathlib
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
feed = (root / "DouDuo/DouyinFeedView.swift").read_text()
extras = (root / "DouDuo/DouyinExtras.swift").read_text()
native_js = (root / "DouDuo/DYNativeJS.swift").read_text()
messages = (root / "DouDuo/DouyinMessages.swift").read_text()
library = (root / "DouDuo/DouyinBridge+Library.swift").read_text()
feed_host = (root / "DouDuo/DYRecommendFeedHost.swift").read_text()


def section(src: str, begin: str, end: str, inclusive_begin: bool = True) -> str:
    start = src.index(begin)
    if not inclusive_begin:
        start += len(begin)
    stop = src.index(end, start)
    return src[start:stop]


eval_src = section(feed, "// BEGIN DYDiggEvaluation", "// END DYDiggEvaluation")
digg_method = section(feed, "    /// 真点赞 / 取消喜欢", "\n    /// 不感兴趣")
like_sync_src = section(extras, "// BEGIN DYLikeSync", "// END DYLikeSync")

swift_source = r"""
import Foundation

func check(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

enum DYActionResult: Equatable {
    case ok
    case notLoggedIn
    case failed(String)
}

""" + eval_src + "\n" + like_sync_src + r"""

struct MockAweme: DYLikeSyncItem {
    let id: String
    var userDigged: Int?
}

@MainActor enum DYNativeTicket { static var hasTicket = false }
@MainActor final class DYCookieJar {
    static let shared = DYCookieJar()
    var pulls = 0
    func pullFromWebKit(tag: String) async { pulls += 1 }
}
@MainActor enum DYPassportVerify {
    enum Outcome: Equatable { case passed, failed(String), cancelled }
    static var outcomes: [Outcome] = []
    static var runs = 0
    static var lastDecision = ""
    static func run(decision: String) async -> Outcome {
        runs += 1
        lastDecision = decision
        return outcomes.isEmpty ? .cancelled : outcomes.removeFirst()
    }
}
@MainActor enum DYLiveModel {
    static var logs = [String]()
    static func log(_ s: String) { logs.append(s) }
}
func ddWrite(_ s: String) {
    Task { @MainActor in DYLiveModel.log(s) }
}

@MainActor final class MockBridge {
    static let diggJS = "diggJS"
    var writeReadyResult = true
    var writeReadyCalls = 0
    var rearmResult = true
    var rearmCalls = 0
    var payloads = [String]()
    var recordedAttempts = [Int]()
    var recordedArgs = [[String: Any]]()

    func ensureWriteReady() async -> Bool {
        writeReadyCalls += 1
        return writeReadyResult
    }

    func rearmWritePage() async -> Bool {
        rearmCalls += 1
        return rearmResult
    }

    func call(_ body: String, args: [String: Any], attempts: Int = 3) async throws -> Data {
        recordedAttempts.append(attempts)
        recordedArgs.append(args)
        let raw = payloads.isEmpty ? #"{"status":500}"# : payloads.removeFirst()
        return Data(raw.utf8)
    }

""" + digg_method + r"""
}

@main
struct Runner {
    static func main() async {
        // 1. DYDiggEvaluator cases
        check(DYDiggEvaluator.evaluate(DYActionResp(status: 200, statusCode: 0, msg: nil)) == .ok,
              "HTTP 200 with statusCode 0 should succeed")
        check(DYDiggEvaluator.evaluate(DYActionResp(status: 200, statusCode: nil, msg: "")) == .failed("抖音返回空响应，点赞未确认生效"),
              "HTTP 200 empty response must fail explicitly")
        check(DYDiggEvaluator.evaluate(DYActionResp(status: 200, statusCode: 8, msg: nil)) == .notLoggedIn,
              "status_code 8 maps to notLoggedIn")
        check(DYDiggEvaluator.evaluate(DYActionResp(status: 200, statusCode: nil, msg: "", verify: "{\"v\":1}")) == .needsVerify("{\"v\":1}"),
              "verify header triggers passport verify")
        check(DYDiggEvaluator.evaluate(DYActionResp(status: 200, statusCode: nil, msg: "", bdt: 1)) == .failed("需要完成安全验证，请先在网页版完成验证后重试"),
              "bdturing flag maps to explicit verification failure")
        check(DYDiggEvaluator.evaluate(DYActionResp(status: 403, statusCode: nil, msg: "", hooked: false)) == .needsRearm("HTTP 403"),
              "hooked=false triggers needsRearm")
        check(DYDiggEvaluator.evaluate(DYActionResp(status: 403, statusCode: nil, msg: "Forbidden", hooked: true)) == .needsRearm("Forbidden"),
              "HTTP 403 triggers needsRearm")

        // 2. DouyinBridge.digg state machine tests
        await MainActor.run {
            DYNativeTicket.hasTicket = false
            DYPassportVerify.runs = 0
            DYCookieJar.shared.pulls = 0
        }

        // Abort when write page isn't ready
        let b1 = await MainActor.run { MockBridge() }
        await MainActor.run { b1.writeReadyResult = false }
        let r1 = try! await b1.digg("a1", like: true, itemType: 0)
        check(r1 == .failed("签名页未就绪，点赞未发送"), "should abort when write page not ready")
        await MainActor.run {
            check(b1.writeReadyCalls == 1 && b1.recordedAttempts.isEmpty, "abort must not fire request")
        }

        // Rearm after 403 / hooked=false and succeed on single retry with attempts=1
        let b2 = await MainActor.run { MockBridge() }
        await MainActor.run {
            b2.payloads = [
                #"{"status":403,"hooked":false,"msg":"签名模块未就绪"}"#,
                #"{"status":200,"statusCode":0,"hooked":true}"#,
            ]
        }
        let r2 = try! await b2.digg("a2", like: true, itemType: 1)
        check(r2 == .ok, "rearm retry should succeed")
        await MainActor.run {
            check(b2.rearmCalls == 1, "should rearm once")
            check(b2.recordedAttempts == [1, 1], "write requests must stay attempts=1")
            check((b2.recordedArgs.first?["itemType"] as? String) == "1", "must propagate Xigua itemType=1")
        }

        // Verify flow -> passed -> retry -> ok
        let b3 = await MainActor.run { MockBridge() }
        await MainActor.run {
            DYNativeTicket.hasTicket = true
            DYPassportVerify.outcomes = [.passed]
            b3.payloads = [
                #"{"status":200,"hooked":true,"verify":"{\"d\":1}"}"#,
                #"{"status":200,"statusCode":0,"hooked":true}"#,
            ]
        }
        let r3 = try! await b3.digg("a3", like: false, itemType: 0)
        check(r3 == .ok, "passport verify pass should retry and succeed")
        await MainActor.run {
            check(b3.writeReadyCalls == 0, "native ticket skips web ensureWriteReady")
            check(DYPassportVerify.runs == 1, "passport verify runs once")
            check(DYCookieJar.shared.pulls == 1, "native ticket pulls WKWebView cookies after verify")
        }

        // Verify cancelled -> fails without retry
        let b4 = await MainActor.run { MockBridge() }
        await MainActor.run {
            DYPassportVerify.outcomes = [.cancelled]
            b4.payloads = [#"{"status":200,"hooked":true,"verify":"{\"d\":2}"}"#]
        }
        let r4 = try! await b4.digg("a4", like: true)
        check(r4 == .failed("已取消身份验证"), "verify cancel stops retry")
        await MainActor.run {
            check(b4.recordedAttempts.count == 1, "verify cancel must not retry")
        }

        // Empty HTTP 200 never fakes success
        let b5 = await MainActor.run { MockBridge() }
        await MainActor.run {
            b5.payloads = [#"{"status":200,"hooked":true}"#]
        }
        let r5 = try! await b5.digg("a5", like: true)
        check(r5 == .failed("抖音返回空响应，点赞未确认生效"), "empty 200 must fail")

        // 3. DYLikeSyncState tests
        let t0 = Date(timeIntervalSince1970: 1_000)
        var state = DYLikeSyncState<MockAweme>(pendingTTL: 45)
        let v1 = MockAweme(id: "1", userDigged: 1)
        let v2 = MockAweme(id: "2", userDigged: 1)
        let vNew = MockAweme(id: "3", userDigged: 0)
        let vNew2 = MockAweme(id: "4", userDigged: 0)

        // Like prepends newest first in projection
        state.record(id: vNew.id, item: vNew, liked: true, now: t0)
        state.record(id: vNew2.id, item: vNew2, liked: true, now: t0.addingTimeInterval(1))
        check(state.overrides["3"] == true && state.overrides["4"] == true, "overrides reflect new likes")
        check(state.needsLikePageSync, "like sets needsLikePageSync")
        let projected = state.project(items: [v1, v2], now: t0.addingTimeInterval(2))
        check(projected.map(\.id) == ["4", "3", "1", "2"], "newest liked videos project at head")
        check(projected.allSatisfy { $0.userDigged == 1 }, "projected items mark userDigged=1")

        // Background first-page sync while server index still lags behind: keeps pending adds, filters pending removals
        state.record(id: "2", item: nil, liked: false, now: t0.addingTimeInterval(2))
        let lagMerged = state.reconcileFirstPage(
            server: ([v1, v2], "18", true),
            existing: (projected, "18", true),
            explicit: false,
            now: t0.addingTimeInterval(3)
        )
        check(lagMerged.items.map(\.id) == ["4", "3", "1"], "server lag keeps pending adds and hides pending unlike")
        check(!state.needsLikePageSync, "reconcile clears needsLikePageSync flag")
        check(state.activePendingAdds(now: t0.addingTimeInterval(3)).map(\.id) == ["4", "3"], "unindexed likes remain pending")

        // Delayed server page finally indexes "3" (but not "4" yet)
        let partialMerged = state.reconcileFirstPage(
            server: ([MockAweme(id: "3", userDigged: 1), v1], "18", true),
            existing: (lagMerged.items, "18", true),
            explicit: false,
            now: t0.addingTimeInterval(5)
        )
        check(partialMerged.items.map(\.id) == ["4", "3", "1"], "server-indexed item promotes cleanly without duplicate")
        check(state.activePendingAdds(now: t0.addingTimeInterval(5)).map(\.id) == ["4"], "indexed item exits pendingAdds")

        // Page 1+ filtering still suppresses unliked item "2" within TTL
        let page2 = state.filterPageItems([MockAweme(id: "2", userDigged: 1), MockAweme(id: "9", userDigged: 0)],
                                          now: t0.addingTimeInterval(6))
        check(page2.map(\.id) == ["9"], "pagination filters pending removals")

        // Rapid unlike then relike restores cleanly
        state.record(id: "4", item: nil, liked: false, now: t0.addingTimeInterval(7))
        check(state.project(items: partialMerged.items, now: t0.addingTimeInterval(7)).map(\.id) == ["3", "1"], "unlike removes immediately")
        state.record(id: vNew2.id, item: vNew2, liked: true, now: t0.addingTimeInterval(8))
        check(state.project(items: [v1], now: t0.addingTimeInterval(8)).map(\.id) == ["4", "1"], "re-like restores to head")

        // Keep loaded tail when scrolled onto page 2+ during background reconcile
        let tailItems = [v1] + (10...30).map { MockAweme(id: "\($0)", userDigged: 1) }
        let multiPage = state.reconcileFirstPage(
            server: ((10...20).map { MockAweme(id: "\($0)", userDigged: 1) }, "11", true),
            existing: (tailItems, "31", false),
            explicit: false,
            now: t0.addingTimeInterval(9)
        )
        check(multiPage.cursor == "31" && !multiPage.hasMore, "keeps existing page 2+ cursor when preserving tail")
        check(multiPage.items.first?.id == "4" && multiPage.items.last?.id == "30", "keeps pending add at head and loaded tail")

        // TTL expiry drops stale pending adds/removals
        let expired = state.project(items: [v1, v2], now: t0.addingTimeInterval(60))
        check(expired.map(\.id) == ["1", "2"], "TTL expiry removes unconfirmed optimistic projections")

        // Explicit refresh resets pagination without resurrecting stale likes
        state.record(id: vNew.id, item: vNew, liked: true, now: t0.addingTimeInterval(70))
        state.record(id: "2", item: nil, liked: false, now: t0.addingTimeInterval(70))
        let explicit = state.reconcileFirstPage(
            server: ([v1, v2], "18", false),
            existing: ([vNew, v1], "36", true),
            explicit: true,
            now: t0.addingTimeInterval(71)
        )
        check(explicit.items.map(\.id) == ["3", "1"], "explicit refresh keeps recently acknowledged changes over stale data")
        check(explicit.cursor == "18" && !explicit.hasMore, "explicit refresh resets pagination to the server head")
        check(state.filterPageItems([v2], now: t0.addingTimeInterval(72)).isEmpty, "a later page must not resurrect a recent unlike")
        let caughtUp = state.reconcileFirstPage(
            server: ([vNew, v1], "20", false), existing: explicit, explicit: true,
            now: t0.addingTimeInterval(73)
        )
        check(caughtUp.items.map(\.id) == ["3", "1"] && state.pendingAdds.isEmpty, "confirmed likes are not duplicated")

        // Like without cached item still sets override and requests sync
        state.record(id: "99", item: nil, liked: true, now: t0.addingTimeInterval(72))
        check(state.overrides["99"] == true && state.needsLikePageSync, "item-less like still marks override and sync")

        // Account switch reset
        state.reset()
        check(state.overrides.isEmpty && !state.needsLikePageSync, "reset clears all session sync state")

        print("PASS swift DYDiggEvaluator + DouyinBridge.digg + DYLikeSyncState")
    }
}
"""

with tempfile.TemporaryDirectory() as tmp:
    src_path = pathlib.Path(tmp) / "test_like_sync.swift"
    bin_path = pathlib.Path(tmp) / "test_like_sync"
    src_path.write_text(swift_source)
    subprocess.run(["swiftc", "-parse-as-library", str(src_path), "-o", str(bin_path)], check=True)
    subprocess.run([str(bin_path)], check=True)

# 4. Structural wiring assertions across all 4 UI modes & bridge layers
assert "Self.isWrite(body) && DYNativeTicket.hasTicket" in native_js, "DYNativeJS must never fall back native-ticket writes to WKWebView"
assert "isWrite && hasNativeTicket" in feed and "DYNativeJS.isWrite(body)" in feed, "DouyinBridge.call must block WKWebView fallback for native-ticket writes"
assert "DYAweme: DYLikeSyncItem" in extras
assert "DYLikeSyncCenter.shared.reset(reason: \"reloadAfterLogin\")" in feed
assert feed.count("DYLikeSyncCenter.shared.reset(reason: \"reloadAfterLogin\")") == 2, "Both feed screens must reset sync state"
assert ".environment(\\.dyMineVisible, mainTab == .mine)" in feed, "Classic TabView must propagate dyMineVisible"
assert ".environment(\\.dyMineVisible, showingMine)" in messages, "Embedded Messages Mine view must propagate dyMineVisible"
assert "reconcileLikesIfVisible()" in extras, "DYMineScreen must reconcile likes on visibility & sync updates"
assert "case .unlike = b" in extras and "DYLikeSyncCenter.shared.record(id: id, item: nil, liked: false)" in extras, "Mine batch unlike must notify DYLikeSyncCenter"
assert "DYLikeSyncCenter.shared.reset(reason: \"accountChanged\")" in extras and "DYLikeSyncCenter.shared.reset(reason: \"secUidChanged\")" in extras
# 首次读到资料（previous 为空）不是换号，不能清掉推荐流里刚点、还没同步的赞
assert "if previous != nil { DYLikeSyncCenter.shared.reset(reason: \"secUidChanged\") }" in extras, "First profile load must keep pending likes"
# 概念模式单独视频页的按钮列要跟首页一样让开时间 / 电池列，且要加在忽略安全区之前
standalone = section(feed, "private func conceptStandaloneRail", "private func actions(")
assert 0 < standalone.find("DYStatusColumnAlign(enabled: alignsToStatusColumn") < standalone.find(".ignoresSafeArea()"), "Standalone concept rail must align to the status column"
assert "var diggItemType: Int" in feed and "$0.diggItemType" in library
assert "feed.syncLikedOverrides()" in feed_host and "feed.liked.removeAll()" in feed_host
print("PASS wiring guards")
