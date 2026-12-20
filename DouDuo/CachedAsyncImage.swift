import SwiftUI
import CryptoKit
import ImageIO

/// 进程级同步图片缓存。
/// NSCache 本身线程安全 → 同步读，不用 actor。
/// 关键：SwiftUI body 是同步计算的，view 重建时（滚动回收 cell）必须能在当前帧
/// 同步拿到已缓存的图，否则会先显示 placeholder（图片消失）再异步复原（延迟出现）。
final class ImageCache {
    static let shared = ImageCache()
    private let cache = NSCache<NSURL, UIImage>()
    // 正在下载中的任务，避免同一 URL 并发重复下载
    private var inflight: [URL: Task<UIImage?, Never>] = [:]
    private let lock = NSLock()
    // 磁盘缓存目录（持久化，跨启动不丢；内存缓存清空/重启后从这里秒读）
    private let diskDir: URL
    private let io = DispatchQueue(label: "imagecache.disk", qos: .utility)

    /// 储存空间页「清理缓存」
    func clear() async -> Bool {
        cache.removeAllObjects()
        let directory = diskDir
        return await withCheckedContinuation { continuation in
            io.async { continuation.resume(returning: DYStorageFiles.resetCacheDirectory(directory)) }
        }
    }

    init() {
        cache.countLimit = 300
        cache.totalCostLimit = 200 * 1024 * 1024 // 200MB
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        diskDir = caches.appendingPathComponent("ImageCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
        trimDiskCache()
    }

    /// URL → 磁盘文件名（哈希，避免非法字符）
    /// ⚠️ 绝不能用 String.hashValue：Swift 的 hashValue 每次进程启动都换随机种子，
    /// 同一个 URL 每次启动算出的文件名都不一样 → 磁盘缓存跨启动 100% 不命中
    /// （上面注释吹的「跨启动不丢」是假的，实际每次启动把所有图重下一遍），
    /// 而且旧文件永远没人认领也没人删，缓存目录只增不减。
    /// SHA256 是确定性的，同一 URL 永远同一文件名。
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private func diskPath(_ url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = String(unsafeUninitializedCapacity: 64) { buf in
            var idx = 0
            for byte in digest {
                buf[idx] = Self.hexDigits[Int(byte >> 4)]
                buf[idx + 1] = Self.hexDigits[Int(byte & 0x0f)]
                idx += 2
            }
            return 64
        }
        return diskDir.appendingPathComponent(name)
    }

    /// 磁盘缓存清理：超上限就按修改时间从旧到新删到上限的 80%。
    /// 启动时后台跑一次。（在这之前没有任何清理逻辑，加上上面的 hashValue bug，
    /// 老用户盘上会积一堆永远命中不了的孤儿文件，这个清理也顺带把它们收掉。）
    private func trimDiskCache(limit: Int = 500 * 1024 * 1024) {
        let dir = diskDir
        io.async {
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            guard let files = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: keys, options: .skipsHiddenFiles
            ) else { return }
            var rows: [(url: URL, size: Int, date: Date)] = []
            var total = 0
            for f in files {
                guard let v = try? f.resourceValues(forKeys: Set(keys)),
                      let size = v.fileSize else { continue }
                rows.append((f, size, v.contentModificationDate ?? .distantPast))
                total += size
            }
            guard total > limit else { return }
            let target = limit * 4 / 5
            for row in rows.sorted(by: { $0.date < $1.date }) {
                if total <= target { break }
                try? fm.removeItem(at: row.url)
                total -= row.size
            }
        }
    }

    /// 同步命中（首帧用）：只查内存，绝不碰磁盘。
    /// ⚠️ 磁盘同步读会卡主线程（Data(contentsOf:) 在主线程跑），
    /// 图片多时滑动画廊每页都同步读盘 → 卡顿。
    /// 磁盘命中改走 diskCachedAsync（后台线程读，不回主线程）。
    func memoryCached(_ url: URL) -> UIImage? {
        cache.object(forKey: url as NSURL)
    }

    /// 异步磁盘命中（后台线程读，命中回填内存，下次走内存）
    func diskCachedAsync(_ url: URL) async -> UIImage? {
        let path = diskPath(url)
        guard let data = try? Data(contentsOf: path) else { return nil }
        guard let img = UIImage(data: data) else { return nil }
        let cost = img.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        cache.setObject(img, forKey: url as NSURL, cost: cost)
        return img
    }

    /// 读原图磁盘缓存的原始字节（后台线程调用）
    func diskData(_ url: URL) -> Data? {
        try? Data(contentsOf: diskPath(url))
    }

    func storeMemory(_ img: UIImage, for key: URL, cost: Int) {
        cache.setObject(img, forKey: key as NSURL, cost: cost)
    }

    /// 兼容旧调用：等价 memoryCached（只内存，不碰磁盘）
    func cached(_ url: URL) -> UIImage? { memoryCached(url) }

    /// 异步加载（缓存未命中时调用）：内存 → 磁盘(后台) → 网络。已在下载中的复用同一个任务。
    func load(_ url: URL) async -> UIImage? {
        if let hit = memoryCached(url) { return hit }

        // NSLock 只能在同步区间里用（async 上下文直接 lock/unlock 在 Swift 6 是错误），
        // 所以查表 + 登记放进 withLock，await 在锁外。
        var created = false
        let task: Task<UIImage?, Never> = lock.withLock {
            if let running = inflight[url] { return running }
            created = true
            let fresh = makeLoadTask(url)
            inflight[url] = fresh
            return fresh
        }
        let result = await task.value
        guard created else { return result }
        lock.withLock { inflight[url] = nil }

        if let img = result {
            let cost = img.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            cache.setObject(img, forKey: url as NSURL, cost: cost)
        }
        return result
    }

    private func makeLoadTask(_ url: URL) -> Task<UIImage?, Never> {
        Task<UIImage?, Never> {
            do {
                // 磁盘命中（后台线程读，不卡 UI）
                if let disk = await self.diskCachedAsync(url) { return disk }
                let data: Data
                var req = URLRequest(url: url)
                req.cachePolicy = .returnCacheDataElseLoad
                let resp: URLResponse
                (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard let img = UIImage(data: data) else {
                    // 诊断：图片拉回来但解不出来（403 文本 / heic 不支持等）——之前一律静默变空白
                    DYLiveModel.log("DDIMG fail http=\(code) bytes=\(data.count) head=\(data.prefix(4).map { String(format: "%02x", $0) }.joined()) host=\(url.host ?? "") ext=\(url.pathExtension)")
                    return nil
                }
                // 写磁盘持久化（后台队列，不阻塞）
                let path = self.diskPath(url)
                self.io.async { try? data.write(to: path, options: .atomic) }
                return img
            } catch {
                DYLiveModel.log("DDIMG error host=\(url.host ?? "") \((error as NSError).code)")
                return nil
            }
        }
    }
}

// MARK: - 缩略图
// 库卡片只有 ~180pt 宽，封面原图中位 830×830、最大 1536px：原来整张解码进内存，
// 且 UIImage(data:) 是懒解码——第一次上屏时在主线程解码，面板一打开十几张同时解 = 卡一下。
// 缩略图在后台用 ImageIO 直接按目标尺寸解码，内存缓存单独一份（key = url#thumbN），原图缓存不受影响。
extension ImageCache {
    func thumbKey(_ url: URL, _ maxPixel: Int) -> URL {
        URL(string: url.absoluteString + "#thumb\(maxPixel)") ?? url
    }

    func memoryThumb(_ url: URL, maxPixel: Int) -> UIImage? {
        memoryCached(thumbKey(url, maxPixel))
    }

    /// 后台下采样：原图优先用内存/磁盘缓存的数据，没有才走 load() 下载（顺带写盘）。同 URL + 尺寸并发去重。
    func loadThumb(_ url: URL, maxPixel: Int) async -> UIImage? {
        let key = thumbKey(url, maxPixel)
        if let hit = memoryCached(key) { return hit }
        var created = false
        let task: Task<UIImage?, Never> = lock.withLock {
            if let running = inflight[key] { return running }
            created = true
            let fresh = Task.detached(priority: .userInitiated) { [self] () -> UIImage? in
                var data = diskData(url)
                if data == nil, let full = await self.load(url) {
                    data = diskData(url) ?? full.jpegData(compressionQuality: 0.9)
                }
                guard let data else { return nil }
                return Self.downsample(data, maxPixel: maxPixel)
            }
            inflight[key] = fresh
            return fresh
        }
        let thumb = await task.value
        guard created else { return thumb }
        lock.withLock { inflight[key] = nil }
        if let thumb {
            let cost = thumb.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            storeMemory(thumb, for: key, cost: cost)
        }
        return thumb
    }

    nonisolated static func downsample(_ data: Data, maxPixel: Int) -> UIImage? {
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, srcOpts) else { return nil }
        let opts = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,   // 在这里（后台）就解码完
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// 与 `AsyncImagePhase` 对应的加载阶段（走 ImageCache，替代系统 `AsyncImage`）。
enum CachedImagePhase {
    case empty
    case success(Image)
    case failure
}

struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    let url: URL?
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: () -> Placeholder
    /// phase 形式的渲染闭包；非 nil 时优先于 content/placeholder。
    private var phaseContent: ((CachedImagePhase) -> Content)?
    /// 非 nil = 只要缩略图（后台按此像素上限下采样解码），库卡片这类小框用
    private var thumbnailMaxPixel: Int?

    // 初始值直接用同步缓存命中：view 重建时缓存里有图就当帧显示，不闪。
    @State private var uiImage: UIImage?
    /// 下载失败（缓存与网络都拿不到）→ phase 形式回 `.failure`
    @State private var failed = false

    init(
        url: URL?,
        thumbnailMaxPixel: Int? = nil,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.url = url
        self.content = content
        self.placeholder = placeholder
        self.thumbnailMaxPixel = thumbnailMaxPixel
        // 关键：初始化时同步命中缓存，作为 @State 的初始值。
        // 这样 view 一构建（含滚动回收后的重建）就有图，body 首帧不会走 placeholder。
        _uiImage = State(initialValue: url.flatMap { Self.memoryHit($0, thumbnailMaxPixel) })
    }

    private static func memoryHit(_ url: URL, _ maxPixel: Int?) -> UIImage? {
        if let maxPixel { return ImageCache.shared.memoryThumb(url, maxPixel: maxPixel) }
        return ImageCache.shared.memoryCached(url)
    }

    /// 按加载阶段渲染（对齐 `AsyncImage(url:) { phase in }` 的写法）。
    init(
        url: URL?,
        @ViewBuilder content: @escaping (CachedImagePhase) -> Content
    ) where Placeholder == EmptyView {
        self.url = url
        self.content = { content(.success($0)) }
        self.placeholder = { EmptyView() }
        self.phaseContent = content
        _uiImage = State(initialValue: url.flatMap { ImageCache.shared.memoryCached($0) })
    }

    var body: some View {
        // 关键：body 同步读缓存作为兜底。即使 @State 因 view 重建被重置，
        // 只要缓存里有图，当前帧也能立刻显示，不会闪回 placeholder。
        // 只读内存缓存——磁盘读改异步（diskCachedAsync），主线程不碰盘。
        let display = uiImage ?? url.flatMap { Self.memoryHit($0, thumbnailMaxPixel) }
        return Group {
            if let phaseContent {
                if let img = display {
                    phaseContent(.success(Image(uiImage: img)))
                } else if failed {
                    phaseContent(.failure)
                } else {
                    phaseContent(.empty)
                }
            } else if let img = display {
                content(Image(uiImage: img))
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            failed = false
            guard let url else { failed = true; return }
            // 始终按当前 url 取图：
            //  - 命中当前 url 的缓存（内存/磁盘）→ 显示（幂等，无网络）
            //  - 未命中（= cacheBust 换了 URL 或首次）→ 后台下载，完成后替换
            // ⚠️ 别用 "uiImage != nil 就 return" —— 重新生成打 cacheBust 后 URL 变了，
            //    但旧图还在 uiImage 里，直接 return 会让新图永远不加载。
            //    下载期间保留旧图（不闪 placeholder），新图就绪后无缝替换。
            if let hit = Self.memoryHit(url, thumbnailMaxPixel) {
                uiImage = hit
                return
            }
            if let maxPixel = thumbnailMaxPixel {
                if let img = await ImageCache.shared.loadThumb(url, maxPixel: maxPixel) {
                    uiImage = img
                } else {
                    failed = true
                }
                return
            }
            if let img = await ImageCache.shared.load(url) {
                uiImage = img
            } else {
                failed = true
            }
        }
    }
}
