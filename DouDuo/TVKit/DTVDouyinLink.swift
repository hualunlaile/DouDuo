// 抖音分享链接 → 无水印视频 / 图片。手机直接读抖音的公开分享页，不登录、不经过我们的服务器。
import AVFoundation
import CoreImage.CIFilterBuiltins
import UIKit

enum DTVDouyinLink {
    struct Failure: LocalizedError, Equatable { let errorDescription: String? }

    enum Target: Equatable { case work(String), short(URL) }

    struct Work: Sendable, Equatable {
        let title: String
        let video: URL?
        let images: [URL]
        var cover: URL? = nil
        var size: CGSize = .zero
        /// 原作者昵称、头像；抖音没给就是空
        var author = ""
        var avatar: URL? = nil
    }

    private static let agent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"

    /// 在线播放用，带上和下载时一样的浏览器标识
    static func asset(_ u: URL) -> AVURLAsset { AVURLAsset(url: u, options: [AVURLAssetHTTPUserAgentKey: agent]) }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpAdditionalHeaders = ["User-Agent": agent]
        c.timeoutIntervalForRequest = 30
        return URLSession(configuration: c)
    }()

    // MARK: 认链接（抖音口令、抖多复制的长链接、短链都行）

    static func target(in text: String) -> Target? {
        guard let d = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for m in d.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let u = m.url, let h = u.host?.lowercased(), isDouyin(h) else { continue }
            if let id = workID(u) { return .work(id) }
            if h == "v.douyin.com", u.path.count > 1, var c = URLComponents(url: u, resolvingAgainstBaseURL: false) {
                c.scheme = "https"
                if let s = c.url { return .short(s) }
            }
        }
        return nil
    }

    private static func isDouyin(_ h: String) -> Bool { ["douyin.com", "iesdouyin.com"].contains { h == $0 || h.hasSuffix("." + $0) } }

    static func workID(_ u: URL) -> String? {
        func ok(_ s: String) -> Bool { (15...22).contains(s.count) && s.allSatisfy { $0.isASCII && $0.isNumber } }
        let p = u.pathComponents
        for (a, b) in zip(p, p.dropFirst()) where ["video", "note", "slides"].contains(a) && ok(b) { return b }
        let q = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return q.first { ["modal_id", "aweme_id"].contains($0.name) && ok($0.value ?? "") }?.value
    }

    // MARK: 取作品

    /// 从口令或链接里认出作品编号；短链要先跳转一次
    static func id(from text: String) async throws -> String {
        guard let t = target(in: text) else { throw Failure(errorDescription: "剪贴板里没有抖音作品链接，先在抖音或抖多里点「复制链接」") }
        switch t {
        case .work(let v): return v
        case .short(let u):
            guard let end = try await get(u).1.url, let v = workID(end) else { throw Failure(errorDescription: "这个链接不是视频或图文作品，可能是主页或直播") }
            return v
        }
    }

    static func work(from text: String) async throws -> Work {
        let id = try await id(from: text)
        let (d, _) = try await get(URL(string: "https://www.iesdouyin.com/share/video/\(id)/")!)
        return try parse(String(decoding: d, as: UTF8.self))
    }

    private static func get(_ u: URL) async throws -> (Data, URLResponse) {
        do { return try await session.data(from: u) } catch {
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw Failure(errorDescription: "连不上抖音，检查一下网络再试")
        }
    }

    static func parse(_ html: String) throws -> Work {
        let changed = Failure(errorDescription: "抖音没有返回作品内容，稍后再试")
        guard let a = html.range(of: "_ROUTER_DATA"), let eq = html.range(of: "{", range: a.upperBound..<html.endIndex),
              let end = html.range(of: "</script>", range: eq.lowerBound..<html.endIndex) else { throw changed }
        let raw = html[eq.lowerBound..<end.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: "; \n\r\t"))
        guard let root = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any], let pages = root["loaderData"] as? [String: Any],
              let info = pages.values.compactMap({ ($0 as? [String: Any])?["videoInfoRes"] as? [String: Any] }).first else { throw changed }
        guard let item = (info["item_list"] as? [[String: Any]])?.first else {
            let why = (info["filter_list"] as? [[String: Any]])?.first?["detail_msg"] as? String
            throw Failure(errorDescription: why.map { "抖音提示：" + $0 } ?? "这个作品看不了，可能已删除或设成了私密")
        }
        let title = (item["desc"] as? String ?? "").components(separatedBy: "#")[0].components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        // 图文：jpeg 原尺寸优先；download_url_list 带水印，不用
        let images = (item["images"] as? [[String: Any]] ?? []).compactMap { i -> URL? in
            let l = i["url_list"] as? [String] ?? []
            return (l.first { $0.contains("aweme-images") && $0.contains(".jpeg") } ?? l.first { $0.contains("aweme-images") } ?? l.first).flatMap(URL.init(string:))
        }
        func size(_ x: [String: Any]?) -> CGSize { CGSize(width: (x?["width"] as? NSNumber)?.doubleValue ?? 0, height: (x?["height"] as? NSNumber)?.doubleValue ?? 0) }
        let clip = item["video"] as? [String: Any]
        let who = item["author"] as? [String: Any]
        let author = (who?["nickname"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let avatar = ((who?["avatar_thumb"] as? [String: Any])?["url_list"] as? [String] ?? []).lazy.compactMap(URL.init(string:)).first { $0.scheme == "https" }
        let cover = ((clip?["cover"] as? [String: Any])?["url_list"] as? [String] ?? []).lazy.compactMap(URL.init(string:)).first { $0.scheme == "https" }
        if !images.isEmpty { return Work(title: title, video: nil, images: images, cover: cover ?? images.first, size: size((item["images"] as? [[String: Any]])?.first), author: author, avatar: avatar) }
        guard let uri = ((item["video"] as? [String: Any])?["play_addr"] as? [String: Any])?["uri"] as? String, !uri.isEmpty, !uri.contains("/") else { throw changed }
        var c = URLComponents(string: "https://aweme.snssdk.com/aweme/v1/play/")!
        c.queryItems = [.init(name: "video_id", value: uri), .init(name: "ratio", value: "1080p"), .init(name: "line", value: "0")]
        return Work(title: title, video: c.url, images: [], cover: cover, size: size(clip), author: author, avatar: avatar)
    }

    /// 下到临时文件；用完由调用方删
    static func download(_ u: URL, ext: String, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let bad = Failure(errorDescription: "抖音的文件没下载成功，稍后再试")
        let r: (URL, URLResponse)
        do { r = try await session.download(from: u, delegate: DTVProgressWatcher(progress)) } catch {
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw bad
        }
        let dst = FileManager.default.temporaryDirectory.appendingPathComponent("dy-\(UUID().uuidString.prefix(8)).\(ext)")
        try FileManager.default.moveItem(at: r.0, to: dst)
        guard (r.1 as? HTTPURLResponse)?.statusCode == 200, FCFeedbackDraft.size(dst) > 1024 else { try? FileManager.default.removeItem(at: dst); throw bad }
        return dst
    }

    // MARK: 竖屏补成横屏：原画面完整居中，两侧是同一画面放大虚化

    static let canvas = CGSize(width: 1920, height: 1080)
    static func isTall(_ s: CGSize) -> Bool { s.width > 0 && s.height > 0 && s.width / s.height < 1.3 }

    static func widen(_ src: CIImage) -> CIImage {
        let img = src.transformed(by: .init(translationX: -src.extent.minX, y: -src.extent.minY)), s = img.extent.size
        let full = CGRect(origin: .zero, size: canvas)
        // 先缩小再虚化，省算力
        let small = img.transformed(by: .init(scaleX: 240 / s.width, y: 240 / s.width))
        let blur = CIFilter.gaussianBlur(); blur.inputImage = small.clampedToExtent(); blur.radius = 8
        let dim = CIFilter.colorControls(); dim.inputImage = blur.outputImage; dim.brightness = -0.12; dim.saturation = 1; dim.contrast = 1
        let up = canvas.width / 240
        let back = dim.outputImage!.transformed(by: CGAffineTransform(translationX: 0, y: -(small.extent.height - canvas.height / up) / 2).concatenating(.init(scaleX: up, y: up)))
        let k = canvas.height / s.height
        let front = img.transformed(by: CGAffineTransform(scaleX: k, y: k).concatenating(.init(translationX: (canvas.width - s.width * k) / 2, y: 0)))
        return front.composited(over: back).cropped(to: full)
    }

    static func widenPhoto(_ jpeg: Data) -> Data? {
        guard let ui = UIImage(data: jpeg), let src = CIImage(data: jpeg, options: [.applyOrientationProperty: true]) else { return nil }
        guard isTall(ui.size) else { return jpeg }
        guard let cg = CIContext().createCGImage(widen(src), from: CGRect(origin: .zero, size: canvas)) else { return nil }
        return UIImage(cgImage: cg).jpegData(compressionQuality: 0.9)
    }

    /// 竖屏视频转成 1920×1080；本来就是横屏的返回 nil，直接用原文件
    static func widenVideo(_ src: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL? {
        let bad = Failure(errorDescription: "视频处理失败，可以关掉「竖屏作品完整显示」再试")
        let asset = AVURLAsset(url: src)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw bad }
        let (size, turn) = try await track.load(.naturalSize, .preferredTransform)
        let box = CGRect(origin: .zero, size: size).applying(turn)
        guard isTall(box.size) else { return nil }
        let comp = try await AVMutableVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { r in r.finish(with: widen(r.sourceImage), context: nil) })
        comp.renderSize = canvas
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1920x1080) else { throw bad }
        nonisolated(unsafe) let ex = session     // states() 就是给导出时并行读进度用的
        ex.videoComposition = comp
        ex.shouldOptimizeForNetworkUse = true
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("dy-wide-\(UUID().uuidString.prefix(8)).mp4")
        do {
            async let watching: Void = { for await s in ex.states(updateInterval: 0.3) { if case .exporting(let p) = s { progress(p.fractionCompleted) } } }()
            try await ex.export(to: out, as: .mp4)
            await watching
            return out
        } catch {
            try? FileManager.default.removeItem(at: out)
            if error is CancellationError { throw error }
            throw bad
        }
    }
}

/// 广场里只存了链接的作品：标题和封面由本机找抖音取，取到的记在缓存目录里
actor DTVDouyinCovers {
    static let shared = DTVDouyinCovers()
    struct Meta: Codable, Sendable {
        let title: String
        let cover: URL?
        /// nil = 老版本存的，没记作者，要重新取
        var author: String?
    }

    private let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("dtv-plaza-covers.json")
    private var known: [String: Meta]
    private var running: [String: Task<Meta?, Never>] = [:]
    private var active = 0

    init() { known = (try? JSONDecoder().decode([String: Meta].self, from: Data(contentsOf: file))) ?? [:] }

    /// fresh：封面地址会过期，图片加载不出来时重新取一次
    func meta(_ link: String, fresh: Bool = false) async -> Meta? {
        if !fresh, let m = known[link], m.author != nil { return m }
        if let t = running[link] { return await t.value }
        let t = Task { await fetch(link) }
        running[link] = t
        let m = await t.value
        running[link] = nil
        if let m {
            if known.count > 500 { known.removeAll() }
            known[link] = m
            try? JSONEncoder().encode(known).write(to: file, options: .atomic)
        }
        return m ?? known[link]
    }

    func image(_ link: String) async -> UIImage? {
        if let u = await meta(link)?.cover, let i = await DTVApp.image(u) { return i }
        guard let u = await meta(link, fresh: true)?.cover else { return nil }
        return await DTVApp.image(u)
    }

    /// 一次最多取 4 个；抖音偶尔回空页面，隔一秒再问一次
    private func fetch(_ link: String) async -> Meta? {
        while active >= 4 { try? await Task.sleep(for: .milliseconds(80)) }
        active += 1
        defer { active -= 1 }
        for i in 0..<2 {
            if i > 0 { try? await Task.sleep(for: .seconds(1)) }
            if let w = try? await DTVDouyinLink.work(from: link) { return Meta(title: w.title, cover: w.cover, author: w.author) }
        }
        return nil
    }
}
