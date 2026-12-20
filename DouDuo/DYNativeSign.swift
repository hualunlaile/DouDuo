// 抖音网页接口 a_bogus 签名（纯 Swift，不依赖 WebView）。
// 算法移植自 Amor5207/douyin-tv（GPL-3.0）的 Abogus.java / Sm3.java，对应网页安全 SDK bdms 1.0.1.20。
// 只依赖 Foundation，便于单元测试与 macOS 命令行对拍。
import Foundation

/// SM3 256 位哈希，与抖音网页签名器逐字节一致。
enum DYSm3 {
    @inline(__always) private static func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 {
        let s = n & 31
        return s == 0 ? x : (x << s) | (x >> (32 - s))
    }

    static func hash(_ data: [UInt8]) -> [UInt8] {
        var r0: UInt32 = 0x7380166f, r1: UInt32 = 0x4914b2b9, r2: UInt32 = 0x172442d7, r3: UInt32 = 0xda8a0600
        var r4: UInt32 = 0xa96f30bc, r5: UInt32 = 0x163138aa, r6: UInt32 = 0xe38dee4d, r7: UInt32 = 0xb0fb0e4e
        let count = data.count
        let bitLen = UInt64(count) &* 8
        let total = ((count + 8) / 64 + 1) * 64

        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 68) { w in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 128) { tail in
                @inline(__always)
                func compress(_ blk: UnsafePointer<UInt8>) {
                    for i in 0..<16 {
                        let p = i &* 4
                        w[i] = (UInt32(blk[p]) << 24) | (UInt32(blk[p &+ 1]) << 16)
                            | (UInt32(blk[p &+ 2]) << 8) | UInt32(blk[p &+ 3])
                    }
                    for i in 16..<68 {
                        var a = w[i &- 16] ^ w[i &- 9] ^ rotl(w[i &- 3], 15)
                        a = a ^ rotl(a, 15) ^ rotl(a, 23)
                        w[i] = a ^ rotl(w[i &- 13], 7) ^ w[i &- 6]
                    }
                    var a = r0, b = r1, c = r2, d = r3
                    var e = r4, f = r5, g = r6, h = r7
                    for j in 0..<16 {
                        let rotA = rotl(a, 12)
                        let ss1 = rotl(rotA &+ e &+ rotl(0x79cc4519, UInt32(j)), 7)
                        let ss2 = ss1 ^ rotA
                        let wj = w[j]
                        let tt1 = (a ^ b ^ c) &+ d &+ ss2 &+ (wj ^ w[j &+ 4])
                        let tt2 = (e ^ f ^ g) &+ h &+ ss1 &+ wj
                        d = c; c = rotl(b, 9); b = a; a = tt1
                        h = g; g = rotl(f, 19); f = e
                        e = tt2 ^ rotl(tt2, 9) ^ rotl(tt2, 17)
                    }
                    for j in 16..<64 {
                        let rotA = rotl(a, 12)
                        let ss1 = rotl(rotA &+ e &+ rotl(0x7a879d8a, UInt32(j)), 7)
                        let ss2 = ss1 ^ rotA
                        let wj = w[j]
                        let tt1 = ((a & b) | (a & c) | (b & c)) &+ d &+ ss2 &+ (wj ^ w[j &+ 4])
                        let tt2 = ((e & f) | (~e & g)) &+ h &+ ss1 &+ wj
                        d = c; c = rotl(b, 9); b = a; a = tt1
                        h = g; g = rotl(f, 19); f = e
                        e = tt2 ^ rotl(tt2, 9) ^ rotl(tt2, 17)
                    }
                    r0 ^= a; r1 ^= b; r2 ^= c; r3 ^= d
                    r4 ^= e; r5 ^= f; r6 ^= g; r7 ^= h
                }

                let fullBlocks = count & ~63
                data.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        var off = 0
                        while off < fullBlocks {
                            compress(base.advanced(by: off))
                            off &+= 64
                        }
                        let rem = count &- fullBlocks
                        let tailLen = total &- fullBlocks
                        tail.initialize(repeating: 0)
                        if rem > 0 {
                            tail.baseAddress!.update(from: base.advanced(by: fullBlocks), count: rem)
                        }
                        tail[rem] = 0x80
                        for i in 0..<8 {
                            tail[tailLen &- 8 &+ i] = UInt8(truncatingIfNeeded: bitLen >> (56 &- 8 &* UInt64(i)))
                        }
                        compress(tail.baseAddress!)
                        if tailLen == 128 { compress(tail.baseAddress!.advanced(by: 64)) }
                    } else {
                        tail.initialize(repeating: 0)
                        tail[0] = 0x80
                        compress(tail.baseAddress!)
                    }
                }
            }
        }

        return [UInt8](unsafeUninitializedCapacity: 32) { out, outCount in
            @inline(__always) func store(_ idx: Int, _ v: UInt32) {
                out[idx] = UInt8(truncatingIfNeeded: v >> 24)
                out[idx &+ 1] = UInt8(truncatingIfNeeded: v >> 16)
                out[idx &+ 2] = UInt8(truncatingIfNeeded: v >> 8)
                out[idx &+ 3] = UInt8(truncatingIfNeeded: v)
            }
            store(0, r0); store(4, r1); store(8, r2); store(12, r3)
            store(16, r4); store(20, r5); store(24, r6); store(28, r7)
            outCount = 32
        }
    }

    static func twice(_ data: [UInt8]) -> [UInt8] { hash(hash(data)) }
}

/// a_bogus 生成器。`userAgent` 必须与实际发请求的 UA 一致，服务端会核对。
enum DYABogus {
    static let s3 = Array("ckdp1h4ZKsUB80/Mfvw36XIgR25+WQAlEi7NLboqYTOPuzmFjJnryx9HVGDaStCe".utf8)
    static let s4 = Array("Dkdpgh2ZmsQB80/MfvV36XI1R45-WUAlEixNLwoqYTOPuzKFjJnry79HbGcaStCe".utf8)
    static let salt = "dhzx"
    static let aid = 6383
    static let pageID = 41079
    static let sdkVersion = "1.0.1.20"
    /// 屏幕/窗口指纹串（与签名时声明的环境一致）
    /// 屏幕/窗口指纹串。⚠️ 签名器是定长 96 字节缓冲（50 + env + 尾部时间戳 + 校验），env 只能用原版这个长度，
    /// 换成更长的串会越界崩溃。实测配 Mac Safari UA 服务端照样认。
    static let env = "1536|747|1536|864|1536|834|1536|864|Win32"

    private static let tlist: [Int] = [
        34, 44, 56, 61, 73, 29, 70, 45, 35, 49,
        38, 66, 51, 68, 28, 48, 64, 47, 30, 71,
        26, 55, 31, 69, 59, 40, 62, 63, 27, 72,
        41, 74, 57, 52, 42, 39, 33, 67, 53, 43,
        65, 46, 36, 24, 60, 32, 79, 80, 84, 85,
    ]

    private static let xorIndices: [Int] = [
        24, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 38, 39, 40, 41, 42, 43, 44, 45,
        46, 47, 48, 49, 51, 52, 53, 55, 56, 57, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68,
        69, 70, 71, 72, 73, 74, 79, 80, 84, 85,
    ]

    /// 缓存 UA 对应的 SM3(base64(rc4(ua))) 摘要字节，避免每次 API 请求重复计算
    private static let uaCacheLock = NSLock()
    nonisolated(unsafe) private static var cachedUA: String?
    nonisolated(unsafe) private static var cachedU21_11: Int = 0
    nonisolated(unsafe) private static var cachedU21_21: Int = 0

    private static func uaDigestBytes(_ userAgent: String) -> (Int, Int) {
        uaCacheLock.lock()
        if cachedUA == userAgent {
            let pair = (cachedU21_11, cachedU21_21)
            uaCacheLock.unlock()
            return pair
        }
        uaCacheLock.unlock()
        let rc = rc4([0, 129, 14], Array(userAgent.trimmingCharacters(in: .whitespaces).utf8))
        let uaEncode = base64(rc, table: s3)
        let u21 = DYSm3.hash(Array(uaEncode.utf8))
        let pair = (Int(u21[11]), Int(u21[21]))
        uaCacheLock.lock()
        cachedUA = userAgent
        cachedU21_11 = pair.0
        cachedU21_21 = pair.1
        uaCacheLock.unlock()
        return pair
    }

    static func rc4(_ key: [UInt8], _ text: [UInt8]) -> [UInt8] {
        guard !key.isEmpty else { return text }
        let keyLen = key.count
        return [UInt8](unsafeUninitializedCapacity: text.count) { out, outCount in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 256) { s in
                for i in 0..<256 { s[i] = UInt8(255 &- i) }
                var j: UInt8 = 0
                var ki = 0
                for i in 0..<256 {
                    let si = s[i]
                    j = j &* si &+ j &+ key[ki]
                    ki &+= 1
                    if ki == keyLen { ki = 0 }
                    let ji = Int(j)
                    s[i] = s[ji]
                    s[ji] = si
                }
                var i: UInt8 = 0
                j = 0
                for n in 0..<text.count {
                    i &+= 1
                    let ii = Int(i)
                    let si = s[ii]
                    j &+= si
                    let ji = Int(j)
                    let sj = s[ji]
                    s[ii] = sj
                    s[ji] = si
                    out[n] = text[n] ^ s[Int(si &+ sj)]
                }
            }
            outCount = text.count
        }
    }

    static func base64(_ data: [UInt8], table: [UInt8]) -> String {
        guard table.count >= 64 else { return "" }
        var out = [UInt8]()
        out.reserveCapacity(data.count * 4 / 3 + 4)
        var i = 0
        while i < data.count {
            let c1 = Int(data[i]); i += 1
            let c2 = i < data.count ? Int(data[i]) : -1; if c2 >= 0 { i += 1 }
            let c3 = i < data.count ? Int(data[i]) : -1; if c3 >= 0 { i += 1 }
            var cc = c1 << 16
            if c2 >= 0 { cc |= c2 << 8 }
            if c3 >= 0 { cc |= c3 }
            out.append(table[(cc & 16515072) >> 18])
            out.append(table[(cc & 258048) >> 12])
            if c2 >= 0 { out.append(table[(cc & 4032) >> 6]) }
            if c3 >= 0 { out.append(table[cc & 63]) }
            if c2 < 0 { out.append(UInt8(ascii: "=")) }
            if c3 < 0 { out.append(UInt8(ascii: "=")) }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func u88Transform(_ u88: [Int], _ x: [Int]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(((u88.count + 2) / 3) * 4)
        var xi = 0, i = 0
        while i < u88.count {
            if i + 2 < u88.count {
                let r = (xi < x.count ? x[xi] : 0) & 0xff; xi += 1
                out.append(UInt8(truncatingIfNeeded: (r & 145) | (u88[i] & 110)))
                out.append(UInt8(truncatingIfNeeded: (r & 66) | (u88[i + 1] & 189)))
                out.append(UInt8(truncatingIfNeeded: (r & 44) | (u88[i + 2] & 211)))
                out.append(UInt8(truncatingIfNeeded: (u88[i] & 145) | (u88[i + 1] & 66) | (u88[i + 2] & 44)))
            } else {
                out.append(UInt8(truncatingIfNeeded: u88[i]))
                if i + 1 < u88.count { out.append(UInt8(truncatingIfNeeded: u88[i + 1])) }
            }
            i += 3
        }
        return out
    }

    private static func buildU88(query: String, form: String, userAgent: String, now: Int64,
                                 enterPageTs: Int64, env: String, u86: [Int]) -> [Int] {
        let salted = query.hasSuffix(salt)
        let u18 = DYSm3.twice(Array((salted ? query : query + salt).utf8))
        let u19 = DYSm3.twice(Array((form + salt).utf8))
        let (u21_11, u21_21) = uaDigestBytes(userAgent)

        let u16 = 129
        let ink = now &- 1
        var u = [Int](repeating: 0, count: 88)
        u[8] = pageID
        u[9] = aid
        u[12] = 3
        u[14] = Int(Int32(truncatingIfNeeded: now))
        u[16] = u16
        u[17] = 14
        u[22] = Int(Int32(truncatingIfNeeded: ink))
        u[24] = 41
        u[26] = Int(Int32(truncatingIfNeeded: (now &- 1721836800000) / 1000 / 60 / 60 / 24 / 14))
        u[27] = 6
        u[28] = Int((now &- enterPageTs &+ 3) & 255)
        u[29] = Int(now & 255)
        u[30] = Int((now >> 8) & 255)
        u[31] = Int((now >> 16) & 255)
        u[32] = Int((now >> 24) & 255)
        u[33] = Int((now >> 32) & 255)
        u[34] = Int((now >> 40) & 255)
        u[35] = u16 & 255
        u[36] = (u16 >> 8) & 255
        u[38] = 75
        u[39] = 0
        u[44] = u[17] & 255
        u[45] = (u[17] >> 8) & 255
        u[46] = (u[17] >> 16) & 255
        u[47] = (u[17] >> 24) & 255
        u[48] = Int(u18[9])
        u[49] = Int(u18[18])
        u[51] = 11
        u[52] = Int(u19[10])
        u[53] = Int(u19[19])
        u[55] = Int(u19[4])
        u[56] = u21_11
        u[57] = u21_21
        u[59] = 12
        u[60] = Int(ink & 255)
        u[61] = Int((ink >> 8) & 255)
        u[62] = Int((ink >> 16) & 255)
        u[63] = Int((ink >> 24) & 255)
        u[64] = Int((ink >> 32) & 255)
        u[65] = Int((ink >> 40) & 255)
        u[66] = u[12]
        u[67] = pageID & 255
        u[68] = (pageID >> 8) & 255
        u[69] = (pageID >> 16) & 255
        u[70] = (pageID >> 24) & 255
        u[71] = aid & 255
        u[72] = (aid >> 8) & 255
        u[73] = (aid >> 16) & 255
        u[74] = (aid >> 24) & 255

        let envCodes = env.unicodeScalars.map { Int($0.value) & 0xff }
        u[78] = envCodes.count
        u[79] = u[78] & 255
        u[80] = (u[78] >> 8) & 255
        let tail = "\((now &+ 3) & 255),"
        let tailCodes = tail.unicodeScalars.map { Int($0.value) & 0xff }
        u[83] = tailCodes.count
        u[84] = u[83] & 255
        u[85] = (u[83] >> 8) & 255

        var x = 0
        for i in 0..<min(8, u86.count) { x ^= u86[i] }
        for idx in xorIndices { x ^= u[idx] }
        u[87] = x & 255

        var out = [Int]()
        out.reserveCapacity(max(96, 51 + envCodes.count + tailCodes.count))
        for idx in tlist { out.append(u[idx]) }
        out += envCodes
        out += tailCodes
        out.append(u[87])
        // 网页签名器用定长 96 字节缓冲：尾部时间戳位数少时剩下的位置是 0，不能截短
        if out.count < 96 { out += [Int](repeating: 0, count: 96 - out.count) }
        return out
    }

    /// 确定性版本（测试对拍用）：随机数全部由调用方给出。
    static func generate(query: String, form: String, userAgent: String, now: Int64, enterPageTs: Int64,
                         env: String = env, u86: [Int], head: [Int], x: [Int]) -> String {
        let u88 = buildU88(query: query, form: form, userAgent: userAgent, now: now,
                           enterPageTs: enterPageTs, env: env, u86: u86)
        let body = u88Transform(u88, x)
        let plain = u86.map { UInt8(truncatingIfNeeded: $0) } + body
        let crypt = rc4([211], plain)
        let framed = head.map { UInt8(truncatingIfNeeded: $0) } + crypt
        return base64(framed, table: s4)
    }

    /// 给一段原始 query（不含 a_bogus）签名；form 为 POST 表单原文（GET 传空串）。
    static func sign(query: String, form: String = "", userAgent: String) -> String {
        var g = SystemRandomNumberGenerator()
        let u86 = (0..<8).map { _ in Int.random(in: 0...255, using: &g) }
        let head = [
            0x01 | (Int.random(in: 0...255, using: &g) & 0xaa),
            0x02 | (Int.random(in: 0...255, using: &g) & 0x55),
            0x50 | (Int.random(in: 0...255, using: &g) & 0x2a),
            0x02 | (Int.random(in: 0...255, using: &g) & 0x15),
        ]
        let x = (0..<32).map { _ in Int.random(in: 0...255, using: &g) }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return generate(query: query, form: form, userAgent: userAgent, now: now, enterPageTs: now,
                        u86: u86, head: head, x: x)
    }
}
