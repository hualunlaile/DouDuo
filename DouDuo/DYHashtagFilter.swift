import Foundation

struct DYHashtagFilter {
    static let storageKey = "douyin_blocked_hashtags_v1"
    private(set) var tags: [String]
    private var keys: Set<String>
    /// 预编译多模匹配索引（当所有屏蔽词与待检文本均落入已证明折叠不变集 ASCII ∪ [U+4E00, U+9FFF] 时走零分配快路径）
    private var fastIndex: FastByteMatcher?

    /// 折叠不变字节集：ASCII (0x00..0x7F) ∪ CJK 基本汉字 (U+4E00..U+9FFF)。
    /// 严格排除所有全角字符 (0xEF)、重音拉丁 (0xC2..0xE3)、组合附加符 (0xCC..0xCD 等)，
    /// 保证与 Foundation `.folding([.caseInsensitive, .widthInsensitive], en_US_POSIX).precomposed` 100% 数学等价。
    private struct FastByteMatcher {
        // 按首字节分桶 + 256-bit 存在位图：单字节 O(1) 跳过 99% 非起始字节
        var mask0: UInt64 = 0, mask1: UInt64 = 0, mask2: UInt64 = 0, mask3: UInt64 = 0
        var buckets: [[[UInt8]]] = Array(repeating: [], count: 256)
        var minLen: Int = Int.max

        init?(keys: Set<String>) {
            guard !keys.isEmpty else { return nil }
            for k in keys {
                guard !k.isEmpty, Self.isInvariantUTF8(k) else { return nil }
                let bytes = Array(k.utf8)
                let first = Int(bytes[0])
                buckets[first].append(bytes)
                if bytes.count < minLen { minLen = bytes.count }
                switch first >> 6 {
                case 0: mask0 |= 1 &<< (first & 63)
                case 1: mask1 |= 1 &<< (first & 63)
                case 2: mask2 |= 1 &<< (first & 63)
                default: mask3 |= 1 &<< (first & 63)
                }
            }
        }

        @inline(__always)
        private func hasFirstByte(_ b: UInt8) -> Bool {
            let v = Int(b)
            let word: UInt64
            switch v >> 6 {
            case 0: word = mask0
            case 1: word = mask1
            case 2: word = mask2
            default: word = mask3
            }
            return (word & (1 &<< (v & 63))) != 0
        }

        @inline(__always)
        static func asciiLower(_ b: UInt8) -> UInt8 {
            (b >= 65 && b <= 90) ? (b | 0x20) : b
        }

        /// 检验整段 UTF-8 是否完全属于折叠不变集（ASCII ∪ U+4E00..U+9FFF）
        static func isInvariantUTF8(_ s: String) -> Bool {
            s.utf8.withContiguousStorageIfAvailable { buf -> Bool in
                let n = buf.count
                var i = 0
                while i < n {
                    let b0 = buf[i]
                    if b0 < 0x80 {
                        i &+= 1
                    } else if b0 >= 0xE5 && b0 <= 0xE9 {
                        guard i + 2 < n else { return false }
                        i &+= 3
                    } else if b0 == 0xE4 {
                        guard i + 2 < n && buf[i + 1] >= 0xB8 else { return false }
                        i &+= 3
                    } else {
                        return false
                    }
                }
                return true
            } ?? false
        }

        /// 检验整段 UTF-8 是否完全属于已穷举证明的折叠集合：
        /// ASCII (0x00..0x7F) ∪ CJK 标点 (U+3001..U+303F) ∪ CJK 基本汉字 (U+4E00..U+9FFF) ∪ 全角 ASCII (U+FF01..U+FF5E)。
        /// 返回 nil 表示遇到集合外字符，需回退 ICU 路径；否则返回匹配结果。
        func matchIfInvariant(_ s: String) -> Bool? {
            s.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
                let n = buf.count
                // 快速单趟：检查不变集并顺手探测是否含全角 ASCII（需折叠）
                var needsFold = false
                var i = 0
                while i < n {
                    let b0 = buf[i]
                    if b0 < 0x80 {
                        i &+= 1
                    } else if b0 >= 0xE5 && b0 <= 0xE9 {
                        guard i + 2 < n else { return nil }
                        i &+= 3
                    } else if b0 == 0xE4 {
                        guard i + 2 < n && buf[i + 1] >= 0xB8 else { return nil }
                        i &+= 3
                    } else if b0 == 0xE3 {
                        guard i + 2 < n && buf[i + 1] == 0x80 && buf[i + 2] >= 0x81 else { return nil }
                        i &+= 3
                    } else if b0 == 0xEF {
                        guard i + 2 < n else { return nil }
                        let b1 = buf[i + 1], b2 = buf[i + 2]
                        if (b1 == 0xBC && b2 >= 0x81) || (b1 == 0xBD && b2 >= 0x80 && b2 <= 0x9E) {
                            needsFold = true
                            i &+= 3
                        } else {
                            return nil
                        }
                    } else {
                        return nil
                    }
                }
                if !needsFold {
                    guard n >= minLen else { return false }
                    return scan(buf.baseAddress!, count: n)
                }
                // 含全角 ASCII（如 ！，。？ＡＢＣ）：单趟零堆分配栈折叠后再匹配
                return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: n) { folded in
                    var outLen = 0
                    var k = 0
                    while k < n {
                        let b0 = buf[k]
                        if b0 < 0x80 {
                            folded[outLen] = Self.asciiLower(b0)
                            outLen &+= 1; k &+= 1
                        } else if b0 == 0xEF {
                            let b1 = buf[k + 1], b2 = buf[k + 2]
                            let ascii = b1 == 0xBC ? (b2 &- 0x60) : (b2 &- 0x20)
                            folded[outLen] = Self.asciiLower(ascii)
                            outLen &+= 1; k &+= 3
                        } else {
                            folded[outLen] = b0
                            folded[outLen &+ 1] = buf[k &+ 1]
                            folded[outLen &+ 2] = buf[k &+ 2]
                            outLen &+= 3; k &+= 3
                        }
                    }
                    guard outLen >= minLen else { return false }
                    return scanPreLowered(folded.baseAddress!, count: outLen)
                }
            } ?? nil
        }

        private func scan(_ ptr: UnsafePointer<UInt8>, count n: Int) -> Bool {
            let limit = n - minLen
            var pos = 0
            while pos <= limit {
                let b0 = Self.asciiLower(ptr[pos])
                if hasFirstByte(b0) {
                    for pat in buckets[Int(b0)] {
                        let plen = pat.count
                        guard pos + plen <= n else { continue }
                        var j = 1
                        while j < plen && Self.asciiLower(ptr[pos &+ j]) == pat[j] { j &+= 1 }
                        if j == plen { return true }
                    }
                }
                pos &+= 1
            }
            return false
        }

        private func scanPreLowered(_ ptr: UnsafePointer<UInt8>, count n: Int) -> Bool {
            let limit = n - minLen
            var pos = 0
            while pos <= limit {
                let b0 = ptr[pos]
                if hasFirstByte(b0) {
                    for pat in buckets[Int(b0)] {
                        let plen = pat.count
                        guard pos + plen <= n else { continue }
                        var j = 1
                        while j < plen && ptr[pos &+ j] == pat[j] { j &+= 1 }
                        if j == plen { return true }
                    }
                }
                pos &+= 1
            }
            return false
        }
    }

    init(rawValue: String = "") {
        let saved = (try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8))) ?? []
        var seen = Set<String>()
        tags = saved.compactMap { DYHashtag.name(from: $0) }
            .filter { seen.insert(DYHashtag.key($0)).inserted }
        keys = seen
        fastIndex = FastByteMatcher(keys: seen)
    }

    var rawValue: String {
        guard let data = try? JSONEncoder().encode(tags) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    func contains(_ tag: String) -> Bool { keys.contains(DYHashtag.key(tag)) }

    /// 关键词屏蔽：标题或话题标签里**含有**这个词就屏蔽——屏蔽「美食」时 #美食推荐、「美食探店」也屏蔽。
    /// 以前只比完整标签，#美食 屏蔽不掉 #美食推荐。忽略大小写和全角/半角。存储沿用原来的键，旧的屏蔽标签自动当关键词用。
    func blocks(description: String, knownNames: [String] = []) -> Bool {
        guard !keys.isEmpty else { return false }
        if let matcher = fastIndex {
            // 注：屏蔽词不含换行符（DYHashtag.name 过滤控制字符），因此跨 "\n" 边界不可能形成匹配，可逐段独立检测
            var allInvariant = true
            if let hit = matcher.matchIfInvariant(description) {
                if hit { return true }
            } else {
                allInvariant = false
            }
            if allInvariant {
                for name in knownNames {
                    if let hit = matcher.matchIfInvariant(name) {
                        if hit { return true }
                    } else {
                        allInvariant = false
                        break
                    }
                }
                if allInvariant { return false }
            }
        }
        let haystack = DYHashtag.key(([description] + knownNames).joined(separator: "\n"))
        return keys.contains { haystack.contains($0) }
    }

    enum AddResult { case added, duplicate, invalid }

    mutating func add(_ input: String) -> AddResult {
        guard let tag = DYHashtag.name(from: input) else { return .invalid }
        guard keys.insert(DYHashtag.key(tag)).inserted else { return .duplicate }
        tags.append(tag)
        fastIndex = FastByteMatcher(keys: keys)
        return .added
    }

    mutating func remove(_ tag: String) {
        let k = DYHashtag.key(tag)
        keys.remove(k)
        tags.removeAll { DYHashtag.key($0) == k }
        fastIndex = FastByteMatcher(keys: keys)
    }
}

extension DYAweme {
    var hashtags: [String] { DYHashtag.names(in: desc, knownNames: hashtagNames ?? []) }
}
