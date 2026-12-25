// 作者有没有开放下载：分享到壁纸广场前查一次，没开放的不能分享。
// 公开分享页里没有这个字段，要用网页打开作品页、读页面自己的详情接口。用全新的无痕网页，不带用户的抖音登录。
// 只看作者的开关（allow_download）；抖音因为「AI 生成」另外拦下载的（download_info）不算没开放。
import UIKit
import WebKit

@MainActor
enum DTVDouyinPermit {
    enum Answer: Equatable { case open, closed, gone(String), unknown }

    static let closedText = "作者没有开放下载，不能分享到壁纸广场"
    static let unknownText = "暂时查不到作者有没有开放下载，稍后再试"

    /// 开放下载才正常返回；没开放、查不到都抛错
    static func require(_ id: String) async throws {
        switch try await check(id) {
        case .open: return
        case .closed: throw DTVDouyinLink.Failure(errorDescription: closedText)
        case .gone(let why): throw DTVDouyinLink.Failure(errorDescription: why.isEmpty ? "这个作品看不了，可能已删除或设成了私密" : "抖音提示：" + why)
        case .unknown: throw DTVDouyinLink.Failure(errorDescription: unknownText)
        }
    }

    static func check(_ id: String, timeout: TimeInterval = 25) async throws -> Answer {
        guard let page = URL(string: "https://www.douyin.com/video/\(id)") else { return .unknown }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        cfg.allowsInlineMediaPlayback = true          // 关掉会弹系统全屏播放器
        cfg.allowsPictureInPictureMediaPlayback = false
        cfg.userContentController.addUserScript(WKUserScript(source: "HTMLMediaElement.prototype.play = function () { return Promise.reject(new DOMException('off', 'NotAllowedError')) };",
                                                            injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800), configuration: cfg)
        web.customUserAgent = agent
        web.isUserInteractionEnabled = false
        web.accessibilityElementsHidden = true
        // 不挂到窗口上，系统会把网页脚本停掉；垫在最底下，用户看不到
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        window?.insertSubview(web, at: 0)
        defer { web.stopLoading(); web.removeFromSuperview() }
        web.load(URLRequest(url: page, timeoutInterval: timeout))

        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            try await Task.sleep(for: .seconds(1.5))
            guard web.url?.host?.hasSuffix("douyin.com") == true,
                  let s = try? await web.callAsyncJavaScript(askJS, arguments: ["id": id], contentWorld: .page) as? String else { continue }
            let a = parse(s, id: id)
            if a != .unknown { DTVApp.log("DDPLAZA permit id=\(id) \(a)"); return a }
        }
        DTVApp.log("DDPLAZA permit id=\(id) unknown")
        return .unknown
    }

    /// 编号对得上、字段是明确的真假才算数，其余一律当没查到
    nonisolated static func parse(_ json: String, id: String) -> Answer {
        guard let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return .unknown }
        if let why = o["gone"] as? String { return .gone(why) }
        guard o["id"] as? String == id, let allow = o["allow"] as? Bool else { return .unknown }
        return allow ? .open : .closed
    }

    private static let agent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15"

    private static let askJS = """
    const stop = new AbortController(); const timer = setTimeout(() => stop.abort(), 6000);
    try {
      const r = await fetch('/aweme/v1/web/aweme/detail/?device_platform=webapp&aid=6383&channel=channel_pc_web&aweme_id=' + id, { credentials: 'include', signal: stop.signal });
      const d = JSON.parse(await r.text()), a = d.aweme_detail;
      if (!a) return JSON.stringify(d.filter_detail ? { gone: String(d.filter_detail.detail_msg || '') } : {});
      const c = a.video_control || {};
      return JSON.stringify({ id: String(a.aweme_id), allow: typeof c.allow_download === 'boolean' ? c.allow_download : null });
    } catch (e) { return '{}' } finally { clearTimeout(timer) }
    """
}
