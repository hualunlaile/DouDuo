// 「壁纸广场」接口：oneduo.app/api/tvwall。上传的图片 / 视频先审核再公开；抖音链接免审，服务器只存链接，标题和封面由看的人的手机找抖音取。
import AVFoundation
import Photos
import UIKit

struct DTVPlazaItem: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: String
    let name: String
    let w: Int
    let h: Int
    let duration: Double
    let bytes: Int
    var likes: Int
    var downloads: Int
    var liked: Bool
    let file: String
    let thumb: String
    /// 抖音作品链接；空 = 用户自己上传的
    var link: String?
    /// 横竖分类 wide / tall；空 = 不知道。旧服务器不给，用尺寸算
    var shape: String?
    var form: String { if let shape, !shape.isEmpty { return shape }; return w > 0 && h > 0 ? (h > w ? "tall" : "wide") : "" }
    /// 只有「我上传的」才有
    var status: String?
    var reason: String?
    /// 上传者自愿留的署名；空 = 匿名
    var author: String?
    var author_from: String?
    var avatar: String?
    var signed: Bool { !(author ?? "").isEmpty }
    var authorFrom: String { author_from == "douyin" ? "抖音" : "红果" }
    var isVideo: Bool { kind == "video" }
    var isDouyin: Bool { !(link ?? "").isEmpty }
    /// 服务器只有链接，没有标题、封面、尺寸（旧版分享的才有）
    var linkOnly: Bool { isDouyin && w == 0 }
    /// 抖音没给尺寸时按横屏算
    var ratio: CGFloat { w > 0 && h > 0 ? CGFloat(w) / CGFloat(h) : 16 / 9 }
    var info: String {
        if isDouyin { return "抖音\(isVideo ? "视频" : "图文")" + (w > 0 && h > 0 ? " · \(w)×\(h)" : "") }
        return "\(isVideo ? "视频" : "图片") · \(w)×\(h) · \(fcBytes(bytes))"
    }
}

/// 署名：昵称、来自哪个平台、缩小过的头像
struct DTVPlazaAuthor: Equatable, Sendable {
    let name: String
    let from: String
    var avatar: Data?

    /// 居中裁成 128 像素的方形 JPEG；服务器最多收 40KB
    static func face(_ url: String?) async -> Data? {
        guard let url, let u = URL(string: url), let (d, _) = try? await URLSession.shared.data(from: u), let img = UIImage(data: d),
              img.size.width > 0, img.size.height > 0 else { return nil }
        let k = 128 / min(img.size.width, img.size.height), w = img.size.width * k, h = img.size.height * k
        let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = true
        let jpg = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 128), format: f).image { _ in
            img.draw(in: CGRect(x: (128 - w) / 2, y: (128 - h) / 2, width: w, height: h))
        }.jpegData(compressionQuality: 0.8)
        return jpg.flatMap { $0.count <= 40 * 1024 ? $0 : nil }
    }
}

enum DTVPlaza {
    struct Failure: LocalizedError { let errorDescription: String? }
    struct Page: Sendable { let items: [DTVPlazaItem]; let more: Bool }
    private struct Resp: Decodable {
        let ok: Bool; let error: String?; let items: [DTVPlazaItem]?; let more: Bool?
        let upload: String?; let part: Int?; let etag: String?
        let id: String?; let liked: Bool?; let likes: Int?; let downloads: Int?
        let item: DTVPlazaItem?; let existed: Bool?
    }

    /// 超过这个大小就分片传（服务器单次请求最多收 100MB）
    static let splitOver = 32 * 1024 * 1024

    static let base: URL = {
        #if DEBUG
        if let s = ProcessInfo.processInfo.environment["DTV_PLAZA_BASE"], let u = URL(string: s) { return u }
        #endif
        return URL(string: "https://oneduo.app")!
    }()

    /// 本机随机 ID（不是硬件号），只用来防重复点赞、限制每天上传数、找回「我上传的」
    /// 一次运行里固定不变：钥匙串万一写不进去，上传的几步也得是同一个编号
    static let device: String = {
        let k = DTVApp.key("plaza.device")
        if let v = DTVKeychain.get(k) { return v }
        let v = UUID().uuidString
        DTVKeychain.set(k, v)
        return v
    }()

    static func url(_ path: String) -> URL { URL(string: path, relativeTo: base)!.absoluteURL }

    private static func request(_ path: String, _ method: String = "GET") -> URLRequest {
        var r = URLRequest(url: url("/api/tvwall/" + path))
        r.httpMethod = method
        r.setValue(device, forHTTPHeaderField: "X-GD-Device")
        r.timeoutInterval = 30
        return r
    }

    private static func parse(_ d: Data, _ resp: URLResponse) throws -> Resp {
        guard let r = try? JSONDecoder().decode(Resp.self, from: d) else {
            throw Failure(errorDescription: "壁纸广场暂时连不上（HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)）")
        }
        guard r.ok else { throw Failure(errorDescription: r.error ?? "操作失败，稍后再试") }
        return r
    }

    private static func call(_ path: String, _ method: String = "GET") async throws -> Resp {
        let (d, r) = try await URLSession.shared.data(for: request(path, method))
        return try parse(d, r)
    }

    static func list(sort: String, kind: String, shape: String, page: Int) async throws -> Page {
        let r = try await call("list?sort=\(sort)&kind=\(kind)&shape=\(shape)&page=\(page)")
        return Page(items: (r.items ?? []).filter { shape.isEmpty || $0.form == shape }, more: r.more ?? false)
    }
    static func mine() async throws -> [DTVPlazaItem] { try await call("mine").items ?? [] }
    static func remove(_ id: String) async throws { _ = try await call("remove/\(id)", "POST") }
    /// copyright = 侵权举报，服务器会先隐藏再复核；其他违规攒够次数才隐藏
    static func report(_ id: String, copyright: Bool) async throws {
        var q = request("report/\(id)", "POST")
        q.setValue("application/json", forHTTPHeaderField: "Content-Type")
        q.httpBody = try JSONEncoder().encode(["type": copyright ? "copyright" : "other"])
        let (d, r) = try await URLSession.shared.data(for: q)
        _ = try parse(d, r)
    }
    static func like(_ id: String) async throws -> (Bool, Int) {
        let r = try await call("like/\(id)", "POST")
        return (r.liked ?? false, r.likes ?? 0)
    }
    static func countDownload(_ id: String) async -> Int? { (try? await call("download/\(id)", "POST"))?.downloads }

    /// 服务器没从抖音读到作品时的提示（oneduo-site 的 lib/douyin.js）
    private static let emptyPage = "抖音没有返回作品内容"

    /// 分享抖音链接：作者开放下载的才能分享，免审，直接公开。existed = 广场里已经有这个作品
    /// own：登录的就是作者本人，不看有没有开放下载
    /// size：作品尺寸，用来分横竖；不知道就现读一次，读不到也照样发
    static func share(_ text: String, video: Bool, author: DTVPlazaAuthor?, own: Bool = false, size: CGSize = .zero) async throws -> (item: DTVPlazaItem, existed: Bool) {
        let work = try await DTVDouyinLink.id(from: text)
        if !own { try await DTVDouyinPermit.require(work) }
        var q = request("share", "POST")
        q.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 只发查过的那个编号；allow_download 告诉服务器这一版查过了，不带的旧版会被拒
        var body = ["text": "https://www.douyin.com/video/\(work)", "kind": video ? "video" : "photo", own ? "own" : "allow_download": "1"]
        var s = size
        if s.width <= 0 || s.height <= 0 { s = (try? await DTVDouyinLink.work(from: text))?.size ?? .zero }
        if s.width > 0, s.height > 0 { body["shape"] = s.height > s.width ? "tall" : "wide" }
        if let a = author { body["author"] = a.name; body["author_from"] = a.from; body["avatar"] = a.avatar?.base64EncodedString() }
        q.httpBody = try JSONEncoder().encode(body)
        // 抖音时不时给服务器回一个空页面，隔一会儿再问就有；这时还没写入，也不占每天的次数
        var tries = 1
        var r: Resp
        while true {
            let (d, resp) = try await URLSession.shared.data(for: q)
            do { r = try parse(d, resp); break } catch let e as Failure where tries < 5 && e.errorDescription?.hasPrefix(emptyPage) == true {
                DTVApp.log("DDPLAZA share empty page, retry \(tries)")
                try await Task.sleep(for: .seconds(tries))
                tries += 1
            }
        }
        guard let i = r.item else { throw Failure(errorDescription: "分享失败，稍后再试") }
        return (i, r.existed ?? false)
    }

    /// 下到临时文件；用完由调用方删
    static func download(_ i: DTVPlazaItem, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        var r = URLRequest(url: url(i.file)); r.timeoutInterval = 60
        let (tmp, resp) = try await URLSession.shared.download(for: r, delegate: DTVProgressWatcher(progress))
        let dst = FileManager.default.temporaryDirectory.appendingPathComponent("plaza-\(UUID().uuidString.prefix(8)).\(i.isVideo ? "mp4" : "jpg")")
        try FileManager.default.moveItem(at: tmp, to: dst)
        guard (resp as? HTTPURLResponse)?.statusCode == 200, FCFeedbackDraft.size(dst) == i.bytes else {
            try? FileManager.default.removeItem(at: dst)
            throw Failure(errorDescription: "壁纸没下载完整，稍后再试")
        }
        return dst
    }

    // MARK: 存到手机相册

    static func askPhotos() async throws {
        let s = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard s == .authorized || s == .limited else {
            let app = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "本 App"
            throw Failure(errorDescription: "没有相册权限：到系统「设置 → \(app) → 照片」里允许添加")
        }
    }

    /// 原文件直接进相册，不重新压缩；相册会把文件搬走，大视频不多占一份空间
    static func saveToPhotos(_ files: [URL], video: Bool) async throws {
        var list: [URL] = []
        for f in files {
            // 有的视频是 MOV 外壳，后缀不对相册可能拒收
            let h = try FileHandle(forReadingFrom: f)
            let head = try h.read(upToCount: 12) ?? Data()
            try? h.close()
            guard video, head.count == 12, head.suffix(4) == Data("qt  ".utf8) else { list.append(f); continue }
            let m = f.deletingPathExtension().appendingPathExtension("mov")
            try FileManager.default.moveItem(at: f, to: m); list.append(m)
        }
        let out = list
        defer { for f in out { try? FileManager.default.removeItem(at: f) } }
        do {
            try await PHPhotoLibrary.shared().performChanges { @Sendable in
                for f in out {
                    let o = PHAssetResourceCreationOptions(); o.shouldMoveFile = true
                    PHAssetCreationRequest.forAsset().addResource(with: video ? .video : .photo, fileURL: f, options: o)
                }
            }
        } catch { throw Failure(errorDescription: "相册没存进去，看看手机空间够不够再试") }
    }

    // MARK: 上传

    /// 处理好、可以直接上传的文件
    struct Ready: Sendable { let url: URL; let isVideo: Bool; let w: Int; let h: Int; let duration: Double; let bytes: Int; let thumb: Data
        /// 后台审核用的极小版，只有视频有
        var preview: URL? = nil
        func delete() { for u in [url, preview].compactMap({ $0 }) { try? FileManager.default.removeItem(at: u) } }
        var info: String { "\(isVideo ? "视频 \(Int(duration.rounded())) 秒" : "图片") · \(w)×\(h) · \(fcBytes(bytes))" }
    }

    static func checkShape(_ w: CGFloat, _ h: CGFloat) throws {
        let a = max(w, h), b = min(w, h)
        guard a >= 1280, b >= 540, a <= 8192, a / b <= 3.6 else { throw Failure(errorDescription: "尺寸不合适：长边至少 1280，短边至少 540，也不能太细长，这个是 \(Int(w))×\(Int(h))") }
    }

    /// 图片：重新编码成 JPEG，拍摄地点等信息不会带上
    static func preparePhoto(_ raw: Data) throws -> Ready {
        guard let jpg = DTVWallpaperModel.jpeg(raw), let img = UIImage(data: jpg) else { throw Failure(errorDescription: "图片读不出来，换一张试试") }
        try checkShape(img.size.width, img.size.height)
        guard let t = thumb(img) else { throw Failure(errorDescription: "封面生成失败") }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("plaza-up-\(UUID().uuidString.prefix(8)).jpg")
        try jpg.write(to: out)
        return Ready(url: out, isVideo: false, w: Int(img.size.width), h: Int(img.size.height), duration: 0, bytes: jpg.count, thumb: t)
    }

    /// 视频：画面和声音的编码数据原样保留，只换个干净的文件外壳（拍摄地点、机型等信息不带）；另做一份极小版给后台审核
    static func prepareVideo(_ src: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> Ready {
        let asset = AVURLAsset(url: src)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure(errorDescription: "视频读不出来，换一段试试") }
        let (size, turn, range) = try await track.load(.naturalSize, .preferredTransform, .timeRange)
        let box = CGRect(origin: .zero, size: size).applying(turn)
        try checkShape(abs(box.width), abs(box.height))
        let seconds = range.duration.seconds
        guard seconds >= 1 else { throw Failure(errorDescription: "视频至少 1 秒") }

        // 只搬画面和第一条声音；相机写进去的定位、运动等附加轨道不带
        let comp = AVMutableComposition()
        guard let ct = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure(errorDescription: "视频处理失败") }
        try ct.insertTimeRange(range, of: track, at: .zero)
        ct.preferredTransform = turn
        if let a = try await asset.loadTracks(withMediaType: .audio).first {
            let part = try await a.load(.timeRange).intersection(range)
            if part.duration > .zero, let at = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try at.insertTimeRange(part, of: a, at: part.start - range.start)
            }
        }
        // 有些声音格式放不进 MP4，就用 MOV 外壳
        let type: AVFileType = await AVAssetExportSession.compatibility(ofExportPreset: AVAssetExportPresetPassthrough, with: comp, outputFileType: .mp4) ? .mp4 : .mov
        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else { throw Failure(errorDescription: "视频处理失败") }
        nonisolated(unsafe) let ex = session     // states() 就是给导出时并行读进度用的
        ex.shouldOptimizeForNetworkUse = true
        ex.metadata = []
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("plaza-up-\(UUID().uuidString.prefix(8)).\(type == .mp4 ? "mp4" : "mov")")
        do {
            async let watching: Void = { for await s in ex.states(updateInterval: 0.3) { if case .exporting(let p) = s { progress(p.fractionCompleted * 0.3) } } }()
            try await ex.export(to: out, as: type)
            await watching
            let done = AVURLAsset(url: out)
            // 导出被截短不能当成功
            guard try await done.load(.duration).seconds > seconds - 0.5 else { throw Failure(errorDescription: "视频没处理完整，请重试") }
            let gen = AVAssetImageGenerator(asset: done)
            gen.appliesPreferredTrackTransform = true
            gen.dynamicRangePolicy = .forceSDR
            gen.maximumSize = CGSize(width: 1280, height: 1280)
            let cg = try await gen.image(at: CMTime(seconds: min(1, seconds / 2), preferredTimescale: 600)).image
            guard let t = thumb(UIImage(cgImage: cg)) else { throw Failure(errorDescription: "封面生成失败") }
            // 小样只是方便审核，做不出来也照常上传，后台会直接看原片
            let small = try? await makePreview(done, seconds: seconds) { progress(0.3 + $0 * 0.7) }
            return Ready(url: out, isVideo: true, w: Int(abs(box.width)), h: Int(abs(box.height)), duration: seconds, bytes: FCFeedbackDraft.size(out), thumb: t, preview: small)
        } catch {
            try? FileManager.default.removeItem(at: out)
            throw error
        }
    }

    /// 审核小样：宽 480、每秒 12 帧、单声道，一分钟约 2MB
    private static func makePreview(_ asset: AVURLAsset, seconds: Double, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let bad = Failure(errorDescription: "小样生成失败")
        guard let v = try await asset.loadTracks(withMediaType: .video).first else { throw bad }
        let sound = try await asset.loadTracks(withMediaType: .audio).first
        let (size, turn) = try await v.load(.naturalSize, .preferredTransform)
        let box = CGRect(origin: .zero, size: size).applying(turn)
        let k = 480 / abs(box.width)
        let w = 480, h = Int((abs(box.height) * k / 2).rounded()) * 2
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: v)
        layer.setTransform(turn.concatenating(CGAffineTransform(translationX: -box.minX, y: -box.minY)).concatenating(CGAffineTransform(scaleX: k, y: k)), at: .zero)
        let step = AVMutableVideoCompositionInstruction()
        step.timeRange = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
        step.layerInstructions = [layer]
        let canvas = AVMutableVideoComposition()
        canvas.renderSize = CGSize(width: w, height: h)
        canvas.frameDuration = CMTime(value: 1, timescale: 12)
        canvas.instructions = [step]
        canvas.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2     // HDR 转成普通画面，浏览器里才不发灰
        canvas.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        canvas.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let reader = try AVAssetReader(asset: asset)
        let vo = AVAssetReaderVideoCompositionOutput(videoTracks: [v], videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        vo.videoComposition = canvas
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("plaza-small-\(UUID().uuidString.prefix(8)).mp4")
        let writer = try AVAssetWriter(outputURL: out, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        // 特别长的视频再降码率，总大小压在服务器上限（60MB）以内
        let rate = max(40_000, min(180_000, Int(40.0 * 1_048_576 * 8 / seconds) - 48_000))
        let vi = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: rate, AVVideoMaxKeyFrameIntervalKey: 60]])
        var made: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(vo, vi)]
        if let sound {
            made.append((AVAssetReaderTrackOutput(track: sound, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
                             AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]),
                         AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000])))
        }
        for (o, i) in made {
            guard reader.canAdd(o), writer.canAdd(i) else { throw bad }
            reader.add(o); writer.add(i)
        }
        nonisolated(unsafe) let (rd, wr, pairs) = (reader, writer, made)
        do {
            guard rd.startReading(), wr.startWriting() else { throw bad }
            wr.startSession(atSourceTime: .zero)
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    var left = Array(pairs.indices)
                    while !left.isEmpty, wr.status == .writing {
                        for n in left {
                            let (o, i) = pairs[n]
                            while i.isReadyForMoreMediaData {
                                guard let s = o.copyNextSampleBuffer(), i.append(s) else { i.markAsFinished(); left.removeAll { $0 == n }; break }
                                if n == 0 { progress(min(1, CMSampleBufferGetPresentationTimeStamp(s).seconds / seconds)) }
                            }
                        }
                        usleep(3000)
                    }
                    c.resume()
                }
            }
            guard rd.status == .completed, wr.status == .writing else { throw bad }
            await wr.finishWriting()
            guard wr.status == .completed else { throw bad }
            return out
        } catch {
            rd.cancelReading()
            if wr.status == .writing { wr.cancelWriting() }
            try? FileManager.default.removeItem(at: out)
            throw error
        }
    }

    private static func thumb(_ img: UIImage) -> Data? {
        let k = min(1, 640 / max(img.size.width, 1), 960 / max(img.size.height, 1))     // 竖图也限高，不然封面超过服务器上限
        let s = CGSize(width: (img.size.width * k).rounded(), height: (img.size.height * k).rounded())
        let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = true
        return UIGraphicsImageRenderer(size: s, format: f).image { _ in img.draw(in: CGRect(origin: .zero, size: s)) }.jpegData(compressionQuality: 0.8)
    }

    static func upload(_ x: Ready, name: String, author: DTVPlazaAuthor?, progress: @escaping @Sendable (Double) -> Void) async throws {
        var form = FCFeedbackAPI.Form()
        for (k, v) in [("kind", x.isVideo ? "video" : "photo"), ("name", name), ("w", "\(x.w)"), ("h", "\(x.h)"), ("duration", "\(x.duration)"), ("bytes", "\(x.bytes)")] { form.field(k, v) }
        form.file("thumb", "thumb.jpg", "image/jpeg", x.thumb)
        if let a = author {
            form.field("author", a.name); form.field("author_from", a.from)
            if let d = a.avatar { form.file("avatar", "avatar.jpg", "image/jpeg", d) }
        }
        var r = request("create", "POST")
        r.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        let (d, resp) = try await URLSession.shared.upload(for: r, from: form.finished())
        guard let id = try parse(d, resp).id else { throw Failure(errorDescription: "上传失败，稍后再试") }
        do {
            if let small = x.preview { await sendPreview(small, id: id) }
            if x.bytes > splitOver { try await uploadParts(x, id: id, progress: progress); return }
            var p = request("file/\(id)", "PUT")
            p.setValue(x.isVideo ? "video/mp4" : "image/jpeg", forHTTPHeaderField: "Content-Type")
            p.timeoutInterval = 300
            let (d2, r2) = try await URLSession.shared.upload(for: p, fromFile: x.url, delegate: Sent(progress))
            _ = try parse(d2, r2)
        } catch {
            _ = try? await call("remove/\(id)", "POST")     // 没传成的不占当天次数
            throw error
        }
    }

    /// 小样传不上去不影响正片：后台会直接看原片
    private static func sendPreview(_ f: URL, id: String) async {
        var p = request("preview/\(id)", "PUT")
        p.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        p.timeoutInterval = 120
        for _ in 0..<2 {
            if let (d, r) = try? await URLSession.shared.upload(for: p, fromFile: f), (try? parse(d, r)) != nil { return }
        }
    }

    /// 大文件：一片一片传，单片断了只重传这一片
    private static func uploadParts(_ x: Ready, id: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        let b = try await call("begin/\(id)", "POST")
        guard let key = b.upload, let size = b.part, size > 0,
              let q = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw Failure(errorDescription: "上传失败，稍后再试") }
        let fh = try FileHandle(forReadingFrom: x.url)
        defer { try? fh.close() }
        struct Part: Encodable { let partNumber: Int; let etag: String }
        struct Done: Encodable { let upload: String; let parts: [Part] }
        var parts: [Part] = [], sent = 0
        while sent < x.bytes {
            guard let d = try fh.read(upToCount: size), !d.isEmpty else { throw Failure(errorDescription: "视频读不出来，请重试") }
            let n = parts.count + 1, before = sent, all = Double(x.bytes), len = Double(d.count)
            var p = request("part/\(id)?n=\(n)&upload=\(q)", "PUT")
            p.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            p.timeoutInterval = 300
            var tries = 0
            while true {
                do {
                    let (r, resp) = try await URLSession.shared.upload(for: p, from: d, delegate: Sent { progress((Double(before) + $0 * len) / all) })
                    guard let tag = try parse(r, resp).etag else { throw Failure(errorDescription: "上传失败，稍后再试") }
                    parts.append(Part(partNumber: n, etag: tag))
                    break
                } catch {
                    tries += 1
                    if tries >= 3 || Task.isCancelled { throw error }
                    try await Task.sleep(for: .seconds(2))
                }
            }
            sent += d.count
        }
        var f = request("finish/\(id)", "POST")
        f.setValue("application/json", forHTTPHeaderField: "Content-Type")
        f.timeoutInterval = 120
        f.httpBody = try JSONEncoder().encode(Done(upload: key, parts: parts))
        let (r, resp) = try await URLSession.shared.data(for: f)
        _ = try parse(r, resp)
    }

    private final class Sent: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let report: @Sendable (Double) -> Void
        init(_ r: @escaping @Sendable (Double) -> Void) { report = r }
        func urlSession(_ s: URLSession, task: URLSessionTask, didSendBodyData n: Int64, totalBytesSent sent: Int64, totalBytesExpectedToSend all: Int64) {
            if all > 0 { report(Double(sent) / Double(all)) }
        }
    }
}
