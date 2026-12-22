import Foundation

/// 边下边播的纯计算部分（不碰网络 / 播放器，脚本测试直接编译跑）：
/// - 已缓存区间的合并与查询
/// - 「现在最多允许下载到哪个字节」：当前播放的条 = 播放位置 + 前瞻秒数；预加载的条 = 只要开头几秒
/// - MP4 顶层盒子解析：找出 mdat（画面数据）从哪开始，用来把「秒」换算成「字节」
enum DYStreamPlan {
    /// 不是当前条、预热池也不留了的挂起请求，过这么多秒才结束
    static let idleRequestMax: TimeInterval = 30
    /// 在后台待了这么久才作废旧连接（短暂下拉控制中心不动）
    static let reviveAfterBackground: TimeInterval = 2

    /// 当前播放的条：比播放位置多下几秒（流量 / 不卡 的平衡点）
    /// 刷视频大多看几秒就划走，多下的基本白下：压到 20 / 15 秒，省流量也少让 Wi-Fi 满速收包发热
    static let lookaheadWiFi: Double = 20
    static let lookaheadCellular: Double = 15
    /// 长视频（3 分钟以上）码率高、下一段 moov 也大，前瞻比短视频多留 5 秒，
    /// 播放到后半段会等数据。只在长视频上放宽，短视频仍用原值，不多吃流量。
    static let lookaheadLongWiFi: Double = 25
    static let lookaheadLongCellular: Double = 20
    static func lookahead(duration: Double, cellular: Bool) -> Double {
        guard duration > 180 else { return cellular ? lookaheadCellular : lookaheadWiFi }
        return cellular ? lookaheadLongCellular : lookaheadLongWiFi
    }
    /// 预加载（还没划到）的条只要开头几秒：划过去能秒开，没划到就不浪费
    static let headSecondsWiFi: Double = 6
    static let headSecondsCellular: Double = 4
    /// 拖进度条 / 文件尾部的 moov：请求落在允许范围外，先给这么多秒的窗口，播放位置跟上后由前瞻接管
    static let jumpWindowSeconds: Double = 8
    /// 不知道文件多大时，第一次只取这么多（够读到 ftyp + moov 头）
    static let probeBytes: Int64 = 512 * 1024
    /// 单次网络请求最多取多少；太大取消不及时，太小握手多
    static let chunkBytes: Int64 = 1 * 1024 * 1024
    /// 请求起点比允许范围还远这么多，才算「跳着读」（拖进度条 / 读尾部 moov）
    static let jumpSlack: Int64 = 512 * 1024
    /// 一次网络请求至少攒够这么多才发（文件尾除外）：播放位置每 0.25 秒推进一点，
    /// 不攒的话会变成几百个 8KB 的小请求，每个都要 0.2–0.4 秒握手 → 播放一直卡
    static let minFetchBytes: Int64 = 512 * 1024
    /// 预热条在画面数据起点之后至少备这么多（长视频 moov 有 500KB+，以前只够 moov，画面一点没有 →
    /// 划过去还要现下，起播 2–3 秒；模拟器实测）
    static let minimumMediaBytes: Int64 = 768 * 1024
    /// 起码的头部数据（防止码率估算偏小时连首帧都不够）

    static let minimumHeadBytes: Int64 = 384 * 1024

    /// 当前条缓冲低于这么多秒时，非当前条的新下载先等一等，带宽先给正在看的
    static let preloadYieldBelow: Double = 8
    /// 让路最多等这么久，之后照常下（暂停 / 播放器不报缓冲时也不会把预热一直卡住）
    static let preloadYieldMax: Double = 6

    /// 非当前条要不要给当前条让路：当前条已整条在本地、或还没报过缓冲（刚划到）都不让
    static func preloadShouldYield(currentBuffered: Double?, currentComplete: Bool) -> Bool {
        guard !currentComplete, let b = currentBuffered, b.isFinite else { return false }
        return b < preloadYieldBelow
    }

    // MARK: 区间

    @inline(__always)
    private static func satAdd(_ base: Int64, _ delta: Int64, limit: Int64 = Int64.max) -> Int64 {
        guard limit > 0 else { return 0 }
        let clampedBase = min(max(0, base), limit)
        guard delta > 0 else { return clampedBase }
        let room = limit - clampedBase
        return delta >= room ? limit : clampedBase + delta
    }

    @inline(__always)
    private static func satOffset(_ base: Int64, bytes: Double, total: Int64) -> Int64 {
        guard total > 0 else { return 0 }
        let start = min(max(0, base), total)
        guard bytes.isFinite, bytes > 0 else { return start }
        let room = total - start
        if bytes >= Double(room) { return total }
        return start + Int64(bytes)
    }

    /// 合并后的有序不重叠区间 [lower, upper)
    static func insert(_ r: Range<Int64>, into ranges: [Range<Int64>]) -> [Range<Int64>] {
        guard !r.isEmpty else { return ranges }
        let n = ranges.count
        if n == 0 { return [r] }
        // 顺序下载 >95% 命中尾部追加/贴边合并，O(1) 零重排
        let last = ranges[n - 1]
        if r.lowerBound > last.upperBound {
            var out = ranges
            out.append(r)
            return out
        }
        if r.lowerBound >= last.lowerBound {
            if r.upperBound <= last.upperBound { return ranges }
            var out = ranges
            out[n - 1] = last.lowerBound..<r.upperBound
            return out
        }
        // 二分找首个 upperBound >= r.lowerBound 的区间下标 lo
        var lo = 0, hiSearch = n
        while lo < hiSearch {
            let mid = lo &+ ((hiSearch &- lo) >> 1)
            if ranges[mid].upperBound < r.lowerBound { lo = mid &+ 1 } else { hiSearch = mid }
        }
        // 二分找首个 lowerBound > r.upperBound 的区间下标 hi
        var hi = lo, hiEnd = n
        while hi < hiEnd {
            let mid = hi &+ ((hiEnd &- hi) >> 1)
            if ranges[mid].lowerBound <= r.upperBound { hi = mid &+ 1 } else { hiEnd = mid }
        }
        let mergedLower = lo < hi ? min(r.lowerBound, ranges[lo].lowerBound) : r.lowerBound
        let mergedUpper = lo < hi ? max(r.upperBound, ranges[hi &- 1].upperBound) : r.upperBound
        let merged = mergedLower..<mergedUpper
        var out: [Range<Int64>] = []
        out.reserveCapacity(n &- (hi &- lo) &+ 1)
        if lo > 0 { out.append(contentsOf: ranges[0..<lo]) }
        out.append(merged)
        if hi < n { out.append(contentsOf: ranges[hi..<n]) }
        return out
    }

    /// 从 offset 起本地连续有多少字节（O(log N) 二分）
    static func contiguous(from offset: Int64, in ranges: [Range<Int64>]) -> Int64 {
        var lo = 0, hi = ranges.count
        while lo < hi {
            let mid = lo &+ ((hi &- lo) >> 1)
            if ranges[mid].upperBound <= offset { lo = mid &+ 1 } else { hi = mid }
        }
        guard lo < ranges.count else { return 0 }
        let r = ranges[lo]
        return r.lowerBound <= offset ? r.upperBound - offset : 0
    }

    /// offset 之后第一个已缓存区间的起点（没有返回 nil）——网络只取到这里为止，后面本地有（O(log N) 二分）
    static func nextCachedStart(after offset: Int64, in ranges: [Range<Int64>]) -> Int64? {
        var lo = 0, hi = ranges.count
        while lo < hi {
            let mid = lo &+ ((hi &- lo) >> 1)
            if ranges[mid].lowerBound <= offset { lo = mid &+ 1 } else { hi = mid }
        }
        return lo < ranges.count ? ranges[lo].lowerBound : nil
    }

    static func covered(_ ranges: [Range<Int64>]) -> Int64 {
        ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }

    static func isComplete(_ ranges: [Range<Int64>], total: Int64) -> Bool {
        total > 0 && ranges.count == 1 && ranges[0].lowerBound == 0 && ranges[0].upperBound >= total
    }

    // MARK: 允许下载到哪

    struct Shape: Equatable {
        var total: Int64
        /// 画面数据起点（moov 在前时 = ftyp + moov 之后）；未知时按 0
        var mediaStart: Int64
        var duration: Double

        private var safeTotal: Int64 { max(0, total) }
        private var safeMediaStart: Int64 { min(max(0, mediaStart), safeTotal) }

        var bytesPerSecond: Double {
            let d = (duration.isFinite && duration > 0.5) ? duration : 60
            return Double(max(safeTotal - safeMediaStart, 1)) / d
        }

        func offset(at seconds: Double) -> Int64 {
            guard seconds.isFinite, seconds > 0 else { return safeMediaStart }
            return DYStreamPlan.satOffset(safeMediaStart, bytes: bytesPerSecond * seconds, total: safeTotal)
        }
    }

    /// 播放位置驱动的上限：当前条 = 位置 + 前瞻；非当前条 = 开头 head 秒
    static func horizon(shape: Shape, playhead: Double?, current: Bool, cellular: Bool) -> Int64 {
        let total = max(0, shape.total)
        guard total > 0 else { return 0 }
        let mediaStart = min(max(0, shape.mediaStart), total)
        let head = cellular ? headSecondsCellular : headSecondsWiFi
        let ahead = Self.lookahead(duration: shape.duration, cellular: cellular)
        let validPlayhead = (playhead.flatMap { $0.isFinite ? max(0, $0) : nil }) ?? 0
        let seconds = current ? max(head, validPlayhead + ahead) : head
        let byTime = shape.offset(at: seconds)
        let minFloor = satAdd(mediaStart, max(minimumHeadBytes, minimumMediaBytes), limit: total)
        return min(total, max(byTime, minFloor))
    }

    static func pickResolution(_ available: [Int], target: Int) -> Int? {
        var bestBelow: Int?
        var lowest: Int?
        for r in available where r > 0 {
            if r <= target {
                if bestBelow == nil || r > bestBelow! { bestBelow = r }
            }
            if lowest == nil || r < lowest! { lowest = r }
        }
        return bestBelow ?? lowest
    }

    static func topUp(base: Int64, fedEnd: Int64?, buffered: Double?, shape: Shape, cellular: Bool) -> Int64 {
        let total = max(0, shape.total)
        guard let fedEnd, let buffered, buffered.isFinite else { return base }
        let short = Self.lookahead(duration: shape.duration, cellular: cellular) - max(0, buffered)
        guard short > 0 else { return base }
        let extra = satOffset(fedEnd, bytes: shape.bytesPerSecond * short * 1.2, total: total)
        return min(total, max(base, extra))
    }

    /// 播放器自己的缓冲还剩不到这么多秒，才在前瞻之外按需放开一小段
    static let onDemandLowWater: Double = 8

    /// 当前条的播放器要的数据超出前瞻：只在它真快没得播（停住等数据 / 缓冲不到 8 秒）时放开一小段。
    /// 缓冲充足时让它等播放推进，下载量跟着播放速度走，不会几秒内把整条长视频下完。
    static func allowsOnDemandStep(starving: Bool, buffered: Double?) -> Bool {
        if starving { return true }
        guard let buffered, buffered.isFinite else { return true }
        return buffered < onDemandLowWater
    }

    /// 跳着读（拖进度 / 尾部 moov）给的临时窗口
    static func jumpWindow(from start: Int64, shape: Shape) -> Range<Int64> {
        let total = max(0, shape.total)
        let clampedStart = min(max(0, start), total)
        let minBytes = Double(1024 * 1024)
        let targetBytes = max(shape.bytesPerSecond * jumpWindowSeconds, minBytes)
        let end = satOffset(clampedStart, bytes: targetBytes, total: total)
        return clampedStart..<end
    }

    /// 某个字节位置能不能下：在播放上限内，或者落在某个跳读窗口里
    /// 跳读窗口的终点不会随播放推进变大：窗口尾巴不足 minFetchBytes 时按 minFetchBytes 放开，
    /// 否则攒批规则会一直等、播放器又在等这段数据，两边互相卡死
    static func allowedEnd(for offset: Int64, horizon: Int64, windows: [Range<Int64>]) -> Int64 {
        var end = horizon
        for w in windows where w.lowerBound <= offset && offset < w.upperBound {
            end = max(end, w.upperBound, satAdd(offset, minFetchBytes))
        }
        return end
    }

    /// 下一段网络请求的范围：从 need 开始，到「下一个已缓存区间 / 允许上限 / 单次上限 / 文件尾」为止
    static func nextFetch(need: Int64, ranges: [Range<Int64>], total: Int64?, allowed: Int64) -> Range<Int64>? {
        guard let total else { return need == 0 ? 0..<probeBytes : nil }
        guard total > 0, need >= 0 else { return nil }
        var start = need
        // 跳过本地已有的
        let cont = contiguous(from: start, in: ranges)
        start = satAdd(start, cont, limit: total)
        guard start < total, start < allowed else { return nil }
        var end = min(total, allowed, satAdd(start, chunkBytes, limit: total))
        let next = nextCachedStart(after: start, in: ranges)
        if let next { end = min(end, next) }
        guard end > start else { return nil }
        // 攒批：不到 minFetchBytes 且后面还有（没碰到文件尾 / 已缓存区间）就先不发，等允许范围再长一点
        let hitsBoundary = end == total || end == next
        if end - start < minFetchBytes, !hitsBoundary, end == allowed { return nil }
        return start..<end
    }

    // MARK: MP4 顶层盒子

    /// 读顶层盒子头找画面数据起点。read(offset, count) 返回本地已有的数据（不够 8 字节返回 nil）。
    /// - moov 在前（抖音绝大多数）：返回 moov 结束的位置——不需要真的读到 mdat 头，开头一段数据就能算出来；
    /// - mdat 在前（moov 在文件尾）：返回 mdat 头之后，尾部 moov 由「跳读窗口」去取。
    static func mediaStart(total: Int64, read: (Int64, Int) -> Data?) -> Int64? {
        guard total >= 8 else { return nil }
        var offset: Int64 = 0
        for _ in 0..<16 {
            guard offset >= 0, total - offset >= 8, let h = read(offset, 16), h.count >= 8 else { return nil }
            let remaining = UInt64(total - offset)
            let b0 = h.startIndex
            var rawSize = (UInt64(h[b0]) << 24) | (UInt64(h[b0 + 1]) << 16) | (UInt64(h[b0 + 2]) << 8) | UInt64(h[b0 + 3])
            let t0 = h[b0 + 4], t1 = h[b0 + 5], t2 = h[b0 + 6], t3 = h[b0 + 7]
            var header: UInt64 = 8
            if rawSize == 1 {
                guard h.count >= 16 else { return nil }
                rawSize = (UInt64(h[b0 + 8]) << 56) | (UInt64(h[b0 + 9]) << 48)
                    | (UInt64(h[b0 + 10]) << 40) | (UInt64(h[b0 + 11]) << 32)
                    | (UInt64(h[b0 + 12]) << 24) | (UInt64(h[b0 + 13]) << 16)
                    | (UInt64(h[b0 + 14]) << 8) | UInt64(h[b0 + 15])
                header = 16
            } else if rawSize == 0 {
                rawSize = remaining
            }
            guard rawSize >= header else { return nil }
            // "moov" = 0x6D 0x6F 0x6F 0x76
            if t0 == 0x6D && t1 == 0x6F && t2 == 0x6F && t3 == 0x76 {
                return rawSize >= remaining ? total : offset + Int64(rawSize)
            }
            // "mdat" = 0x6D 0x64 0x61 0x74
            if t0 == 0x6D && t1 == 0x64 && t2 == 0x61 && t3 == 0x74 {
                return header >= remaining ? total : offset + Int64(header)
            }
            guard rawSize <= remaining else { return nil }
            offset += Int64(rawSize)
        }
        return nil
    }
}
