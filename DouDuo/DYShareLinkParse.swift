import Foundation

/// 认抖音视频 / 主页链接（纯函数，单元测试直接编这个文件）
enum DYShareLink {
    enum Target: Equatable {
        /// 已经知道作品 ID（长链接 / 分享页 / modal_id）
        case video(String)
        /// 主页（sec_uid）
        case user(String)
        /// 短链，要先跟随跳转才能拿到 ID
        case short(URL)
    }

    private static let douyinNeedle: [UInt8] = Array("douyin.com".utf8)
    private static let linkDetectorLock = NSLock()
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? (b | 0x20) : b
    }

    /// 零分配快速预筛：所有受信任抖音域名（douyin.com / *.douyin.com / iesdouyin.com / *.iesdouyin.com）均含 "douyin.com"
    private static func containsDouyinDomain(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = bytes.count, m = douyinNeedle.count
        guard n >= m else { return false }
        let limit = n - m
        var i = 0
        while i <= limit {
            if asciiLower(bytes[i]) == douyinNeedle[0] {
                var j = 1
                while j < m && asciiLower(bytes[i + j]) == douyinNeedle[j] { j += 1 }
                if j == m { return true }
            }
            i += 1
        }
        return false
    }

    @inline(__always)
    private static func isURLTokenByte(_ b: UInt8) -> Bool {
        // 可见 ASCII，排除空白/引号/尖括号/常见分隔符
        b > 0x20 && b < 0x7F && b != 0x22 && b != 0x3C && b != 0x3E && b != 0x5C && b != 0x60
    }

    @inline(__always)
    private static func isTrailingPunct(_ b: UInt8) -> Bool {
        b == 0x2E || b == 0x2C || b == 0x21 || b == 0x3F || b == 0x29 || b == 0x5D || b == 0x3B || b == 0x27
    }

    /// 零正则快路径：直接在 UTF-8 字节上找 http(s)://... 链接并解析；仅对非常规裸域名回退缓存的 NSDataDetector
    static func target(in text: String) -> Target? {
        var fastHit: Target?
        var hasDouyin = false
        let fastHandled = text.utf8.withContiguousStorageIfAvailable { bytes -> Bool in
            hasDouyin = containsDouyinDomain(bytes)
            guard hasDouyin else { return true }
            let n = bytes.count
            var i = 0
            while i + 10 < n {
                // 匹配 "://"
                if bytes[i] == 0x3A && bytes[i + 1] == 0x2F && bytes[i + 2] == 0x2F {
                    var start = -1
                    if i >= 5
                        && asciiLower(bytes[i - 5]) == 0x68 && asciiLower(bytes[i - 4]) == 0x74
                        && asciiLower(bytes[i - 3]) == 0x74 && asciiLower(bytes[i - 2]) == 0x70
                        && asciiLower(bytes[i - 1]) == 0x73 {
                        start = i - 5
                    } else if i >= 4
                        && asciiLower(bytes[i - 4]) == 0x68 && asciiLower(bytes[i - 3]) == 0x74
                        && asciiLower(bytes[i - 2]) == 0x74 && asciiLower(bytes[i - 1]) == 0x70 {
                        start = i - 4
                    }
                    if start >= 0 {
                        var end = i + 3
                        while end < n && isURLTokenByte(bytes[end]) { end += 1 }
                        while end > i + 3 && isTrailingPunct(bytes[end - 1]) { end -= 1 }
                        if end > i + 3 {
                            let s = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<end]), as: UTF8.self)
                            if let url = URL(string: s), let t = target(for: url) {
                                fastHit = t
                                return true
                            }
                        }
                        i = end
                        continue
                    }
                }
                i += 1
            }
            return false
        }
        if let fastHit { return fastHit }
        if fastHandled == true && !hasDouyin { return nil }
        // 若是非连续存储字符串，先做快速预筛
        if fastHandled == nil && !text.localizedCaseInsensitiveContains("douyin.com") { return nil }
        // 兜底：无 scheme 裸链接等罕见格式，复用静态 NSDataDetector（加锁防多线程竞争）
        guard let detector = linkDetector else { return nil }
        let ns = text as NSString
        linkDetectorLock.lock()
        let matches = detector.matches(in: text, range: NSRange(location: 0, length: ns.length))
        linkDetectorLock.unlock()
        for match in matches {
            guard let url = match.url else { continue }
            if let t = target(for: url) { return t }
        }
        return nil
    }

    private static func isTrustedHost(_ host: String) -> Bool {
        host == "douyin.com" || host.hasSuffix(".douyin.com")
            || host == "iesdouyin.com" || host.hasSuffix(".iesdouyin.com")
    }

    static func target(for url: URL) -> Target? {
        guard let host = url.host?.lowercased() else { return nil }
        if host == "v.douyin.com" {
            return url.path.count > 1 ? .short(url) : nil
        }
        guard isTrustedHost(host) else { return nil }
        if let id = videoID(in: url) { return .video(id) }
        if let sec = userSecUID(in: url) { return .user(sec) }
        if host == "iesdouyin.com", url.path.count > 1, url.path.count <= 12 {
            return .short(url)
        }
        return nil
    }

    /// 短链跳转后的落地地址：作品优先，其次主页
    static func landing(_ url: URL) -> Target? {
        if let id = videoID(in: url) { return .video(id) }
        if let sec = userSecUID(in: url) { return .user(sec) }
        return nil
    }

    /// www.douyin.com/user/<sec_uid>、iesdouyin.com/share/user/<sec_uid>、?sec_uid=<sec_uid>
    static func userSecUID(in url: URL) -> String? {
        var prevIsUser = false
        for part in url.path.split(separator: "/") {
            if prevIsUser {
                let sec = String(part)
                if isSecUID(sec) { return sec }
            }
            prevIsUser = (part == "user")
        }
        if let rawQuery = url.query, rawQuery.contains("sec_uid") {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let v = query.first(where: { $0.name == "sec_uid" })?.value, isSecUID(v) { return v }
        }
        return nil
    }

    /// sec_uid 固定以 MS4wLjABAAAA 开头，整串 50 多到 80 位，只有字母数字和 - _
    private static func isSecUID(_ s: String) -> Bool {
        guard s.hasPrefix("MS4wLjABAAAA") else { return false }
        let n = s.utf8.count
        guard n >= 40 && n <= 120 else { return false }
        return s.utf8.allSatisfy { b in
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 95
        }
    }

    /// www.douyin.com/video/<id>、/note/<id>、iesdouyin.com/share/video/<id>/、?modal_id=<id>
    static func videoID(in url: URL) -> String? {
        var expectID = false
        for part in url.path.split(separator: "/") {
            if expectID {
                let id = String(part)
                if isID(id) { return id }
            }
            expectID = (part == "video" || part == "note")
        }
        if let rawQuery = url.query,
           rawQuery.contains("modal_id") || rawQuery.contains("aweme_id") || rawQuery.contains("vid") {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            for key in ["modal_id", "aweme_id", "vid"] {
                if let v = query.first(where: { $0.name == key })?.value, isID(v) { return v }
            }
        }
        return nil
    }

    private static func isID(_ s: String) -> Bool {
        let n = s.utf8.count
        guard n >= 15 && n <= 22 else { return false }
        return s.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
}
