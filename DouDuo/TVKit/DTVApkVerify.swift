// 安装包验签（APK Signature Scheme v2）：第三方安装包推给电视之前，在手机上确认它确实由指定证书签名、且整包没被改过。
// 只认一个签名者；证书指纹、签名、整包摘要三样都对才算通过。规范：source.android.com/docs/security/features/apksigning/v2
import Foundation
import CryptoKit
import Security

enum DTVApkVerify {
    enum Failure: Error, Equatable {
        case notAPK          // 不是完整的 APK / 没有 v2 签名
        case wrongSigner     // 签名证书不是指定的那张
        case badSignature    // 签名对不上
        case modified        // 内容和签名里的摘要对不上
    }

    /// `certSHA256`：签名证书 DER 的 SHA‑256（小写十六进制）。不通过就抛错。
    static func verify(_ apk: Data, certSHA256: String) throws {
        let z = try layout(apk)
        var signers = Reader(try v2Block(apk, z))
        var list = Reader(try signers.prefixed())
        var signer = Reader(try list.prefixed())
        guard list.atEnd else { throw Failure.wrongSigner }

        let signedData = try signer.prefixed()
        var signatures = Reader(try signer.prefixed())

        var signed = Reader(signedData)
        var digests = Reader(try signed.prefixed())
        var certs = Reader(try signed.prefixed())
        let certDER = try certs.prefixed()
        guard hex(SHA256.hash(data: certDER)) == certSHA256.lowercased() else { throw Failure.wrongSigner }
        guard let cert = SecCertificateCreateWithData(nil, certDER as CFData), let key = SecCertificateCopyKey(cert) else { throw Failure.wrongSigner }

        // 挑一个认识的算法：签名用证书里的公钥验，不信签名块里另附的那份公钥
        var used: Algorithm?
        while !signatures.atEnd {
            var one = Reader(try signatures.prefixed())
            let id = try one.u32(), sig = try one.prefixed()
            guard used == nil, let a = Algorithm(rawValue: id) else { continue }
            guard SecKeyVerifySignature(key, a.sec, signedData as CFData, sig as CFData, nil) else { throw Failure.badSignature }
            used = a
        }
        guard let algo = used else { throw Failure.badSignature }

        var want: Data?
        while !digests.atEnd {
            var one = Reader(try digests.prefixed())
            let id = try one.u32(), d = try one.prefixed()
            if id == algo.rawValue { want = d }
        }
        guard let want else { throw Failure.badSignature }
        let got = algo.sha512 ? contentDigest(apk, z, SHA512.self) : contentDigest(apk, z, SHA256.self)
        guard got == want else { throw Failure.modified }
    }

    // MARK: - 签名算法

    private enum Algorithm: UInt32 {
        case pssSHA256 = 0x0101, pssSHA512 = 0x0102, rsaSHA256 = 0x0103, rsaSHA512 = 0x0104, ecSHA256 = 0x0201, ecSHA512 = 0x0202
        var sha512: Bool { self == .pssSHA512 || self == .rsaSHA512 || self == .ecSHA512 }
        var sec: SecKeyAlgorithm {
            switch self {
            case .pssSHA256: .rsaSignatureMessagePSSSHA256
            case .pssSHA512: .rsaSignatureMessagePSSSHA512
            case .rsaSHA256: .rsaSignatureMessagePKCS1v15SHA256
            case .rsaSHA512: .rsaSignatureMessagePKCS1v15SHA512
            case .ecSHA256: .ecdsaSignatureMessageX962SHA256
            case .ecSHA512: .ecdsaSignatureMessageX962SHA512
            }
        }
    }

    // MARK: - 文件结构

    /// [0, block) 内容区 · [block, cd) 签名块 · [cd, eocd) 中央目录 · [eocd, end) 目录尾
    private struct Layout { var block: Int, cd: Int, eocd: Int }

    private static func layout(_ d: Data) throws -> Layout {
        guard d.count > 22 + 32 else { throw Failure.notAPK }
        var eocd = d.count - 22
        let lowest = max(0, d.count - 22 - 0xFFFF)
        while eocd >= lowest {
            if u32(d, eocd) == 0x0605_4b50, Int(u16(d, eocd + 20)) == d.count - eocd - 22 { break }
            eocd -= 1
        }
        guard eocd >= lowest else { throw Failure.notAPK }
        let cd = Int(u32(d, eocd + 16)), cdSize = Int(u32(d, eocd + 12))
        guard cd >= 32, cd + cdSize == eocd else { throw Failure.notAPK }
        guard d.subdata(in: at(d, cd - 16)..<at(d, cd)) == Data("APK Sig Block 42".utf8) else { throw Failure.notAPK }
        let size = u64(d, cd - 24)
        guard size >= 24, size <= UInt64(cd - 8) else { throw Failure.notAPK }
        let block = cd - Int(size) - 8
        guard u64(d, block) == size else { throw Failure.notAPK }
        return Layout(block: block, cd: cd, eocd: eocd)
    }

    private static func v2Block(_ d: Data, _ z: Layout) throws -> Data {
        var i = z.block + 8
        let end = z.cd - 24
        while i + 12 <= end {
            let len = u64(d, i)
            guard len >= 4, len <= UInt64(end - i - 8) else { throw Failure.notAPK }
            if u32(d, i + 8) == 0x7109_871a { return d.subdata(in: at(d, i + 12)..<at(d, i + 8 + Int(len))) }
            i += 8 + Int(len)
        }
        throw Failure.notAPK
    }

    /// 三段内容各按 1MB 切块求摘要，再对「块摘要串」求一次。目录尾里的「中央目录位置」按没有签名块时的值算。
    private static func contentDigest<H: HashFunction>(_ d: Data, _ z: Layout, _: H.Type) -> Data {
        var tail = d.subdata(in: at(d, z.eocd)..<d.endIndex)
        withUnsafeBytes(of: UInt32(z.block).littleEndian) { tail.replaceSubrange(16..<20, with: $0) }
        var parts = Data(), count: UInt32 = 0
        func add(_ s: Data) {
            var o = s.startIndex
            while o < s.endIndex {
                let e = min(o + 1_048_576, s.endIndex)
                var h = H()
                h.update(data: [0xa5]); h.update(data: le(UInt32(e - o))); h.update(data: s[o..<e])
                parts.append(contentsOf: h.finalize()); count += 1
                o = e
            }
        }
        add(d[at(d, 0)..<at(d, z.block)]); add(d[at(d, z.cd)..<at(d, z.eocd)]); add(tail)
        var top = H()
        top.update(data: [0x5a]); top.update(data: le(count)); top.update(data: parts)
        return Data(top.finalize())
    }

    // MARK: - 小工具

    private static func at(_ d: Data, _ o: Int) -> Int { d.startIndex + o }
    private static func u16(_ d: Data, _ o: Int) -> UInt16 { UInt16(d[at(d, o)]) | UInt16(d[at(d, o + 1)]) << 8 }
    private static func u32(_ d: Data, _ o: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(d[at(d, o + $1)]) << (8 * UInt32($1)) } }
    private static func u64(_ d: Data, _ o: Int) -> UInt64 { UInt64(u32(d, o)) | UInt64(u32(d, o + 4)) << 32 }
    private static func le(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 { d.map { String(format: "%02x", $0) }.joined() }

    /// 顺序读「4 字节长度 + 内容」；越界一律按坏包处理
    private struct Reader {
        private let d: Data
        private var i = 0
        init(_ d: Data) { self.d = Data(d) }
        var atEnd: Bool { i >= d.count }
        mutating func u32() throws -> UInt32 {
            guard d.count - i >= 4 else { throw Failure.notAPK }
            defer { i += 4 }
            return DTVApkVerify.u32(d, i)
        }
        mutating func prefixed() throws -> Data {
            let n = Int(try u32())
            guard n <= d.count - i else { throw Failure.notAPK }
            defer { i += n }
            return d.subdata(in: i..<(i + n))
        }
    }
}
