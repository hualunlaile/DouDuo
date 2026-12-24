#!/usr/bin/env python3
"""Exercise DouyinBridge navigation callbacks without WebKit, network or wall-clock delays."""
from pathlib import Path
import subprocess
import tempfile

feed = (Path(__file__).resolve().parents[1] / "DouDuo/DouyinFeedView.swift").read_text()
start = feed.index("    func webView(_ webView: WKWebView, didCommit navigation:")
end = feed.index("    #if DEBUG\n    private static var hookProbeStarted", start)
pending = feed.index("    private func markSignPending()")
dead = feed.index("    func webViewWebContentProcessDidTerminate(")
revive = feed[dead:feed.index("    private func releaseReadyWaiters()", dead)]
call = feed[feed.index("    func call(_ body: String, args:"):]
call = call[:call.index("\n    }\n")]
assert call.index("revivePageIfDead()") < call.index("web.callAsyncJavaScript"), "call must reopen a reclaimed page first"
write = feed[feed.index("    func ensureWriteReady()"):]
write = write[:write.index("\n    }\n")]
assert write.index("revivePageIfDead()") < write.index("waitReady()"), "writes must reopen a reclaimed page first"
methods = revive + feed[start:end] + feed[pending:feed.index("\n    }", pending) + len("\n    }")]

swift = r"""
import Foundation
import CoreGraphics

class WKNavigation {}
class WKWebView {
    var url: URL? = URL(string: "https://www.douyin.com/")
    var loads = 0
    func load(_ request: URLRequest) { loads += 1; url = request.url }
    var frame = CGRect.zero
    var evaluations = 0
    func evaluateJavaScript(_ script: String, completionHandler: (Any?, Error?) -> Void) {
        evaluations += 1
    }
}
@MainActor final class UIApplication {
    enum State { case active, background }
    static let shared = UIApplication()
    var applicationState = State.active
}
enum DDPerfExperiment { static func on(_ key: String) -> Bool { false } }
enum DYChatWebSession { static let freezeJS = "" }
enum DYLiveModel { static func log(_ message: String) {} }

@MainActor final class Bridge {
    let startURL: URL
    let web = WKWebView()
    static let quietPageJS = "quiet"
    var ready = true, signReady = true, signGen = 1, pageFailCount = 0
    var signStartedAt = Date()
    var pageDead = false, revivedAt = Date.distantPast
    func reopen() -> Bool { revivePageIfDead() }
    var released = 0
    var duringHooks: () -> Void = {}
    var duringSigning: () -> Void = {}

    // Drive the delayed block and the following task independently.
    var delayed: () -> Void = {}
    var work: @MainActor () async -> Void = {}
    var DispatchQueue: Bridge { self }
    var main: Bridge { self }
    func asyncAfter(deadline: DispatchTime, execute: @escaping () -> Void) { delayed = execute }
    func Task(_ action: @escaping @MainActor () async -> Void) { work = action }
    func releaseReadyWaiters() { released += 1 }
    func waitWriteHooks(seconds: Double) async -> Bool { duringHooks(); return true }
    func writeHookState() async -> String { "ready" }
    func finishSigning(gen: Int) async {
        duringSigning()
        if gen == signGen { signReady = true }
    }
    init(_ host: String = "www.douyin.com") { startURL = URL(string: "https://" + host)! }
    func commit() { webView(web, didCommit: WKNavigation()) }
    func finish() { webView(web, didFinish: WKNavigation()) }
""" + methods + r"""
}

@main struct Tests {
    @MainActor static func main() async {
        let page = Bridge()
        page.commit()
        precondition(!page.ready && !page.signReady && page.signGen == 2)
        page.finish()
        page.commit()
        page.delayed()
        precondition(!page.ready && !page.signReady && page.released == 0)
        page.finish()
        page.delayed()
        await page.work()
        precondition(page.ready && page.signReady && page.released == 1 && page.web.evaluations == 1)

        for stage in ["scheduled", "hooks", "signing"] {
            let race = Bridge()
            race.commit()
            race.finish()
            race.delayed()
            if stage == "scheduled" { race.commit() }
            if stage == "hooks" { race.duringHooks = { race.commit() } }
            if stage == "signing" { race.duringSigning = { race.commit() } }
            await race.work()
            precondition(!race.ready && !race.signReady && race.web.evaluations == 0, stage)
        }
        // Reclaimed in the background: stop claiming ready, reopen on next use, only once.
        UIApplication.shared.applicationState = .background
        let gone = Bridge()
        gone.webViewWebContentProcessDidTerminate(gone.web)
        precondition(!gone.ready && !gone.signReady && gone.web.loads == 0)
        precondition(gone.reopen() && gone.web.loads == 1)
        precondition(!gone.reopen() && gone.web.loads == 1)
        // Reclaimed in the foreground: reopen now, but do not loop when it dies again right away.
        UIApplication.shared.applicationState = .active
        let front = Bridge()
        front.webViewWebContentProcessDidTerminate(front.web)
        front.webViewWebContentProcessDidTerminate(front.web)
        precondition(front.web.loads == 1 && front.reopen() && front.web.loads == 2)
        // No callback: a "ready" page without a URL is dead; a healthy page is left alone.
        let silent = Bridge()
        precondition(!silent.reopen() && silent.web.loads == 0)
        silent.web.url = nil
        precondition(silent.reopen() && !silent.ready && silent.web.loads == 1)

        let live = Bridge("live.douyin.com")
        live.commit()
        precondition(live.ready && live.signGen == 1)
    }
}
"""
with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "Readiness.swift"
    binary = Path(directory) / "readiness"
    source.write_text(swift)
    subprocess.run(["swiftc", "-parse-as-library", str(source), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
print("PASS: page replacement, stale callbacks, current document, reclaimed page and live page")
