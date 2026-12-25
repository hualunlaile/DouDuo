// 电视桌面 Aerial 的壁纸：用它自带的「手机设置」接口（电视上 8790 端口，地址里带 8 位口令）传图片 / 视频、切换、删除。
// 只走局域网。扫一次电视「控制中心 → 个性化」里的二维码就记住，不需要开 ADB。
import Foundation

struct DTVAerialLink: Hashable {
    var host: String
    var port: Int
    var token: String
    var base: URL { URL(string: "http://\(host):\(port)/\(token)/")! }

    /// 只认局域网 IPv4 + 8 位口令，形如 `http://192.168.1.20:8790/abcd2345/`
    init?(_ raw: String) {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "：", with: ":").replacingOccurrences(of: "。", with: ".")
        if !t.contains("://") { t = "http://" + t }
        guard let u = URLComponents(string: t), u.scheme == "http", let h = u.host, u.port == 8790 else { return nil }
        let oct = h.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) ?? -1 }
        guard oct.count == 4, oct.allSatisfy({ (0...255).contains($0) }) else { return nil }
        let local = oct[0] == 10 || oct[0] == 127 || (oct[0] == 192 && oct[1] == 168) || (oct[0] == 172 && (16...31).contains(oct[1]))
        let path = u.path.split(separator: "/").map(String.init)
        guard local, let k = path.first, k.count == 8, k.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber) }) else { return nil }
        host = h; port = 8790; token = k
    }

    // 口令能改电视设置，存钥匙串
    /// v1 是最近用的那台（老版本只有它），v2 是连过的全部电视，一行一个地址
    private static let key = "aerial.link.v1"
    private static let listKey = "aerial.links.v2"
    static func load() -> DTVAerialLink? { DTVKeychain.get(key).flatMap { DTVAerialLink($0) } }
    static func all() -> [DTVAerialLink] {
        let list = (DTVKeychain.get(listKey) ?? "").split(separator: "\n").compactMap { DTVAerialLink(String($0)) }
        guard let now = load(), !list.contains(now) else { return list }
        return [now] + list
    }
    static func find(host: String) -> DTVAerialLink? { all().first { $0.host == host } }
    /// 记住这台并设为最近用的。地址或口令相同的算同一台（电视换了 IP、重置过口令），替换旧的
    func save() {
        var list = Self.all()
        let at = list.firstIndex { $0.host == host || $0.token == token } ?? list.count
        list.removeAll { $0.host == host || $0.token == token }
        list.insert(self, at: min(at, list.count))
        Self.store(list)
        DTVKeychain.set(Self.key, base.absoluteString)
    }
    static func forget(_ link: DTVAerialLink) {
        let rest = all().filter { $0 != link }
        store(rest)
        guard load() == link else { return }
        if let next = rest.first { DTVKeychain.set(key, next.base.absoluteString) } else { DTVKeychain.delete(key) }
    }
    private static func store(_ list: [DTVAerialLink]) { DTVKeychain.set(listKey, list.map(\.base.absoluteString).joined(separator: "\n")) }

    /// 给人看的名字。两台电视可能同名，所以总带上 IP
    var label: String { (DTVRecent.load().first { $0.host == host }?.name ?? "电视") + " · " + host }
}

struct DTVAerialState: Decodable {
    struct Item: Decodable, Identifiable, Equatable { var id: String; var kind: String; var title: String }
    struct Film: Decodable, Equatable { var id: String; var name: String }
    var selected: String
    var wallpapers: [Item]
    var videos: [Film]
    var videoRoom: Int64
    var screensaver: String?
    // 各接口附带的结果
    var saved: Bool?
    var added: Int?
    var kidsLocked: Bool?
}

enum DTVAerialError: LocalizedError, Equatable {
    case offline, relink, kids, noRoom, refused
    var errorDescription: String? {
        switch self {
        case .offline: "连不上电视桌面。确认电视开着、Aerial 在运行，手机和电视在同一个 Wi‑Fi。如果电视上还装了 HaloTV，它可能占用了同一个端口"
        case .relink: "电视上的连接地址变了，请重新扫码"
        case .kids: "电视开着儿童 / 长辈模式，请先在电视上退出再传"
        case .noRoom: "电视剩余空间不够放这个视频"
        case .refused: "电视没有收下这个文件，可能格式不支持或存储空间不足"
        }
    }
}

struct DTVAerialClient {
    let link: DTVAerialLink
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.waitsForConnectivity = false
        c.connectionProxyDictionary = [:]     // 局域网直连，不走系统代理
        return URLSession(configuration: c)
    }()

    private func request(_ path: String, query: [URLQueryItem] = [], timeout: Double = 10) -> URLRequest {
        var c = URLComponents(url: link.base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            c.queryItems = query
            // URLComponents 不转义「+」，电视那边会当成空格
            c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    }

    private func decode(_ data: Data, _ resp: URLResponse) throws -> DTVAerialState {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 { throw DTVAerialError.relink }
        guard code == 200, let st = try? JSONDecoder().decode(DTVAerialState.self, from: data) else { throw DTVAerialError.refused }
        if st.kidsLocked == true { throw DTVAerialError.kids }
        return st
    }

    private func run(_ req: URLRequest) async throws -> DTVAerialState {
        let r: (Data, URLResponse)
        do { r = try await Self.session.data(for: req) } catch {
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw DTVAerialError.offline
        }
        return try decode(r.0, r.1)
    }

    private func post(_ path: String, _ form: [String: String]) async throws -> DTVAerialState {
        var req = request(path)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "-._~")
        req.httpBody = Data(form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: ok) ?? "")" }.joined(separator: "&").utf8)
        return try await run(req)
    }

    func state() async throws -> DTVAerialState { try await run(request("api/state")) }
    func select(_ id: String) async throws -> DTVAerialState { try await post("api/wallpaper", ["id": id]) }
    func deletePhoto(_ id: String) async throws -> DTVAerialState { try await post("api/delete", ["id": id]) }
    func deleteVideo(_ id: String) async throws -> DTVAerialState {
        try await post("api/videos/delete", ["id": id.hasPrefix("video:") ? String(id.dropFirst(6)) : id])
    }

    func thumbnail(_ id: String) async -> Data? {
        guard let r = try? await Self.session.data(for: request("thumb/\(id)")), (r.1 as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return r.0
    }

    /// 传图片。Aerial 收下后会自己把它设成当前壁纸；`use` 为 false 时换回原来那张。
    func sendPhoto(_ jpeg: Data, use: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> DTVAerialState {
        let before = try await state()
        let mark = "guoduo-\(UUID().uuidString)"
        var body = Data("--\(mark)\r\nContent-Disposition: form-data; name=\"photo0\"; filename=\"photo.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        body.append(jpeg); body.append(Data("\r\n--\(mark)--\r\n".utf8))
        var req = request("api/upload", timeout: 60)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(mark)", forHTTPHeaderField: "Content-Type")
        let st = try await upload(req, body: .data(body), progress: progress)
        guard (st.added ?? 0) > 0 else { throw DTVAerialError.refused }
        if use { return st }
        var back = try await select(before.selected)
        back.added = st.added
        return back
    }

    /// 传视频（mp4 / mov），静音循环播放。
    func sendVideo(_ file: URL, name: String, use: Bool, progress: @escaping @Sendable (Double) -> Void) async throws -> DTVAerialState {
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0
        let before = try await state()
        guard size > 0, size <= before.videoRoom else { throw DTVAerialError.noRoom }
        var req = request("api/videos/send", query: [URLQueryItem(name: "name", value: name)], timeout: 120)
        req.httpMethod = "POST"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let st = try await upload(req, body: .file(file), progress: progress)
        guard st.saved == true else { throw DTVAerialError.refused }
        let old = Set(before.videos.map(\.id))
        guard use, let new = st.videos.first(where: { !old.contains($0.id) }) else { return st }
        return try await select("video:\(new.id)")
    }

    private enum Body { case data(Data), file(URL) }
    private func upload(_ req: URLRequest, body: Body, progress: @escaping @Sendable (Double) -> Void) async throws -> DTVAerialState {
        let r: (Data, URLResponse)
        do {
            switch body {
            case .data(let d): r = try await Self.session.upload(for: req, from: d, delegate: SendWatcher(progress))
            case .file(let f): r = try await Self.session.upload(for: req, fromFile: f, delegate: SendWatcher(progress))
            }
        } catch {
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw DTVAerialError.offline
        }
        return try decode(r.0, r.1)
    }

    private final class SendWatcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let report: @Sendable (Double) -> Void
        init(_ r: @escaping @Sendable (Double) -> Void) { report = r }
        func urlSession(_ s: URLSession, task: URLSessionTask, didSendBodyData n: Int64, totalBytesSent sent: Int64, totalBytesExpectedToSend all: Int64) {
            if all > 0 { report(min(1, Double(sent) / Double(all))) }
        }
    }
}
