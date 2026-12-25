import SwiftUI
import Darwin
import Security

/// 「电视正在播」：找到同一个 Wi‑Fi 里的电视端，看它在播什么，进遥控器。两个 App 的电视端接口相同。
/// 电视端接口（端口 8765 起，局域网服务名见 DTVApp.bonjour）：
///   GET  /api/pair/info   电视名、要不要遥控密码
///   POST /api/pair/bind   {device,password} → {token}，只有电视设了遥控密码才需要
///   GET  /api/status      正在播：id / title / author / cover / position·duration（毫秒）/ paused / playing / digg·collect·comment·share
///   POST /api/remote/key  {key} 遥控按键，只在抖多里有效
///   POST /api/control     {action,version} 暂停、上一条、下一条
struct DTVPaired: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var host: String
    var port: Int
}

struct DTVStatus: Decodable, Equatable {
    var id: String?
    var title: String?
    var author: String?
    var cover: String?
    var position: Double?
    var duration: Double?
    var paused: Bool?
    var playing: Bool?
    var rest: Bool?
    /// 电视没拿到作品信息时不给这几个数，界面就不显示
    var digg: Int?
    var comment: Int?
    var collect: Int?
    var share: Int?
    /// 电视上登录的账号赞没赞、收没收藏
    var liked: Bool?
    var collected: Bool?
    /// 图文作品没有进度，也不能暂停
    var note: Bool?
    var live: Bool?
    var controllable: Bool?
    var version: Int?
    /// 短剧：第几集（1 起）、起播中
    var episode: Int?
    var loading: Bool?

    var active: Bool { playing == true && !(id ?? "").isEmpty }
    var progressText: String? {
        guard let duration, duration > 0 else { return nil }
        return Self.clock(position ?? 0) + " / " + Self.clock(duration)
    }
    static func clock(_ ms: Double) -> String {
        let s = Int(max(0, ms) / 1000)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }
}

enum DTVRemoteError: LocalizedError {
    case offline, needPassword(String), server(String)
    var errorDescription: String? {
        switch self {
        case .offline: "连不上：确认电视开着\(DTVApp.name)，并和手机在同一个 Wi‑Fi"
        case .needPassword(let m), .server(let m): m
        }
    }
}

struct DTVClient {
    let host: String
    let port: Int
    var token: String? = nil

    struct Info: Decodable { let id: String; let name: String; let remoteOn: Bool? }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    func call(_ path: String, body: [String: Any]? = nil, timeout: Double = 4) async throws -> Data {
        guard let url = URL(string: "http://\(host):\(port)\(path)") else { throw DTVRemoteError.offline }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        if let token { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, resp: URLResponse
        do { (data, resp) = try await Self.session.data(for: req) } catch {
            if Task.isCancelled { throw CancellationError() }
            throw DTVRemoteError.offline
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200 { return data }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let msg = obj?["error"] as? String ?? "电视返回 \(code)"
        throw obj?["needPassword"] as? Bool == true ? DTVRemoteError.needPassword(msg) : DTVRemoteError.server(msg)
    }

    func info() async throws -> Info { try JSONDecoder().decode(Info.self, from: await call("/api/pair/info")) }
    func status() async throws -> DTVStatus { try JSONDecoder().decode(DTVStatus.self, from: await call("/api/status")) }
    func key(_ key: String) async throws { _ = try await call("/api/remote/key", body: ["key": key]) }
    func control(_ action: String, version: Int?) async throws {
        var body: [String: Any] = ["action": action]
        if let version { body["version"] = version }
        _ = try await call("/api/control", body: body)
    }
    func linkAerial(code: String) async throws { _ = try await call("/api/aerial/link", body: ["code": code]) }
    func bind(password: String) async throws -> String {
        let d = try await call("/api/pair/bind", body: ["device": "\(DTVApp.name) iOS", "password": password])
        guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any], let t = o["token"] as? String else {
            throw DTVRemoteError.server("电视没有返回授权")
        }
        return t
    }
}

/// 遥控授权按电视编号存钥匙串
private enum DTVToken {
    private static func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: DTVApp.tokenService, kSecAttrAccount as String: DTVApp.tokenAccount(id)]
    }
    static func get(_ id: String) -> String? {
        var out: CFTypeRef?
        let q = query(id).merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ id: String, _ token: String) throws {
        SecItemDelete(query(id) as CFDictionary)
        let attrs: [String: Any] = [kSecValueData as String: Data(token.utf8),
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let st = SecItemAdd(query(id).merging(attrs) { $1 } as CFDictionary, nil)
        if st != errSecSuccess { throw DTVRemoteError.server("密码对了，但手机没能存下授权（\(st)）") }
    }
    static func remove(_ id: String) { SecItemDelete(query(id) as CFDictionary) }
}

/// 把扫到的 Aerial 口令交给同一台电视上的 App，电视端「作为 Aerial 壁纸」就不用再输
enum DTVAerialHandoff {
    static func send(host: String, code: String) async throws {
        var ports = [8765]
        if let d = UserDefaults.standard.data(forKey: DTVApp.devicesKey),
           let v = try? JSONDecoder().decode([DTVPaired].self, from: d), let tv = v.first(where: { $0.host == host }), tv.port != 8765 {
            ports.insert(tv.port, at: 0)
        }
        for port in ports {
            guard let info = try? await DTVClient(host: host, port: port).info() else { continue }
            do { try await DTVClient(host: host, port: port, token: DTVToken.get(info.id)).linkAerial(code: code) }
            catch DTVRemoteError.needPassword { throw DTVRemoteError.server("电视设了遥控密码，先到「电视遥控器」里输一次") }
            return
        }
        throw DTVRemoteError.offline
    }
}

@MainActor @Observable
final class DTVFinder: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    enum Phase: Equatable { case loading, ready(DTVStatus), locked, failed(String) }
    private static let key = DTVApp.devicesKey

    private(set) var devices: [DTVPaired] = []
    private(set) var phases: [String: Phase] = [:]
    /// 现在连得上的电视（要输密码的也算）；连不上的只记着，不显示，恢复后自动出来
    private(set) var online: Set<String> = []
    var reachable: [DTVPaired] { devices.filter { online.contains($0.id) } }
    /// 连续没连上的次数：偶尔丢一次不算离线，免得列表闪
    @ObservationIgnored private var misses: [String: Int] = [:]
    /// 系统不让搜本地网络
    private(set) var denied = false
    @ObservationIgnored private var browser: NetServiceBrowser?
    @ObservationIgnored private var resolving: [NetService] = []

    override init() {
        super.init()
        devices = Self.load()
    }

    func start() {
        guard browser == nil else { return }
        denied = false
        let b = NetServiceBrowser()
        b.delegate = self
        b.searchForServices(ofType: DTVApp.bonjour, inDomain: "local.")
        browser = b
    }

    func stop() {
        browser?.stop(); browser = nil
        resolving.forEach { $0.stop() }; resolving = []
    }

    func remember(_ tv: DTVPaired) {
        if let i = devices.firstIndex(where: { $0.id == tv.id }) {
            guard devices[i] != tv else { return }
            devices[i] = tv
        } else { devices.append(tv) }
        save()
    }

    func forget(_ tv: DTVPaired) {
        devices.removeAll { $0.id == tv.id }
        phases[tv.id] = nil
        online.remove(tv.id)
        misses[tv.id] = nil
        DTVToken.remove(tv.id)
        save()
    }

    /// 真正连上过（读到过状态）的电视；只是在局域网里搜到、或卡在密码那步的不算
    private static let connectedKey = DTVApp.connectedKey
    static func connected() -> [DTVPaired] {
        let ids = Set(UserDefaults.standard.stringArray(forKey: connectedKey) ?? [])
        return load().filter { ids.contains($0.id) || DTVToken.get($0.id) != nil }
    }
    static func everConnected() -> Bool { !connected().isEmpty }
    private static func load() -> [DTVPaired] {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([DTVPaired].self, from: $0) } ?? []
    }
    private static func markConnected(_ id: String) {
        var ids = UserDefaults.standard.stringArray(forKey: connectedKey) ?? []
        guard !ids.contains(id) else { return }
        ids.append(id)
        UserDefaults.standard.set(ids, forKey: connectedKey)
    }

    private func save() { if let d = try? JSONEncoder().encode(devices) { UserDefaults.standard.set(d, forKey: Self.key) } }

    func refresh() async {
        await withTaskGroup(of: Void.self) { group in
            for tv in devices { group.addTask { await self.refresh(tv) } }
        }
    }

    func client(_ tv: DTVPaired) -> DTVClient { DTVClient(host: tv.host, port: tv.port, token: DTVToken.get(tv.id)) }

    func refresh(_ tv: DTVPaired) async {
        let next: Phase
        do {
            next = .ready(try await client(tv).status())
        } catch is CancellationError { return
        } catch DTVRemoteError.needPassword { next = .locked
        } catch { next = .failed(error.localizedDescription) }
        // 等结果的时候电视换了地址或被移除：这份结果作废
        guard devices.contains(tv) else { return }
        if case .ready = next { Self.markConnected(tv.id) }
        switch next {
        case .ready, .locked:
            misses[tv.id] = 0
            if !online.contains(tv.id) { online.insert(tv.id) }
        default:
            misses[tv.id, default: 0] += 1
            if misses[tv.id, default: 0] >= 2, online.contains(tv.id) { online.remove(tv.id) }
        }
        if phases[tv.id] != next { phases[tv.id] = next }
    }

    @discardableResult
    func add(address: String) async throws -> DTVPaired {
        guard let (host, port) = Self.parse(address) else { throw DTVRemoteError.server("地址不对，照电视「手机遥控」里显示的填，例如 192.168.1.20:8765") }
        let info = try await DTVClient(host: host, port: port).info()
        if info.remoteOn == false { throw DTVRemoteError.server("电视上关掉了手机遥控，先到电视的设置里打开") }
        let tv = DTVPaired(id: info.id, name: info.name, host: host, port: port)
        remember(tv)
        await refresh(tv)
        return tv
    }

    func unlock(_ tv: DTVPaired, password: String) async throws {
        try DTVToken.set(tv.id, try await DTVClient(host: tv.host, port: tv.port).bind(password: password))
        await refresh(tv)
    }

    static func parse(_ raw: String) -> (String, Int)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "：", with: ":").replacingOccurrences(of: "。", with: ".")
        if !s.contains("://") { s = "http://" + s }
        guard let u = URL(string: s), let host = u.host else { return nil }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ Int($0).map { (0...255).contains($0) } ?? false }) else { return nil }
        return (host, u.port ?? 8765)
    }

    /// 同一台电视可能广播出几个地址（网线和 Wi‑Fi 同时接着、换过 IP）：新地址连得上才换掉原来的
    private func found(_ tv: DTVPaired) async {
        if let old = devices.first(where: { $0.id == tv.id }), (old.host, old.port) != (tv.host, tv.port) {
            guard let info = try? await DTVClient(host: tv.host, port: tv.port).info(), info.id == tv.id else { return }
        }
        remember(tv)
        await refresh(tv)
    }

    private static func ipv4(_ addresses: [Data]) -> String? {
        for d in addresses {
            let ip: String? = d.withUnsafeBytes { raw in
                guard raw.count >= MemoryLayout<sockaddr_in>.size else { return nil }
                var sin = raw.loadUnaligned(as: sockaddr_in.self)
                guard sin.sin_family == sa_family_t(AF_INET) else { return nil }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
                return String(cString: buf)
            }
            if let ip { return ip }
        }
        return nil
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated { denied = true }
    }
    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            service.delegate = self
            resolving.append(service)
            service.resolve(withTimeout: 5)
        }
    }
    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated {
            guard let ip = Self.ipv4(sender.addresses ?? []) else { return }
            resolving.removeAll { $0 === sender }
            let txt = sender.txtRecordData().map(NetService.dictionary(fromTXTRecord:)) ?? [:]
            let id = txt["id"].flatMap { String(data: $0, encoding: .utf8) } ?? "\(ip):\(sender.port)"
            let tv = DTVPaired(id: id, name: sender.name, host: ip, port: sender.port)
            Task { await found(tv) }
        }
    }
    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated { resolving.removeAll { $0 === sender } }
    }
}

/// 连过网络调试、现在调试口还通的电视：电视端没开也能遥控
@MainActor @Observable
final class DTVSystemFinder {
    private(set) var online: [DTVDevice] = []
    @ObservationIgnored private var misses: [String: Int] = [:]

    func refresh() async {
        let known = DTVRecent.load()
        let up = await withTaskGroup(of: String?.self) { g in
            for d in known { g.addTask { await DTVScanner.probe(d.host, port: d.port, timeout: 1.5) ? d.id : nil } }
            var out: Set<String> = []
            for await id in g { if let id { out.insert(id) } }
            return out
        }
        guard !Task.isCancelled else { return }
        let old = Set(online.map(\.id))
        // 偶尔丢一次不算离线，免得列表闪
        let next = known.filter { d in
            misses[d.id] = up.contains(d.id) ? 0 : misses[d.id, default: 0] + 1
            return up.contains(d.id) || (old.contains(d.id) && misses[d.id, default: 0] < 2)
        }
        if next != online { online = next }
    }
}

struct DTVRemoteScreen: View {
    /// 从 App 的「扫一扫」进来时带着扫到的内容，打开就处理
    var initialScan: String? = nil
    @State private var scanning = false
    @State private var scanned: String?
    @State private var usedInitial = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var finder = DTVFinder()
    @State private var system = DTVSystemFinder()
    @State private var searchedLong = false
    @State private var actions = DTVActions()
    @State private var remote: DTVRemoteTarget?
    @State private var locked: DTVPaired?
    @State private var password = ""
    @State private var addingAddress = false
    @State private var address = ""
    @State private var message: String?

    /// 电视端开着的电视已经在上面列出来，这里不重复
    private var systemOnly: [DTVDevice] {
        let hosts = Set(finder.reachable.map(\.host))
        return system.online.filter { !hosts.contains($0.host) }
    }

    var body: some View {
        List {
            if let hint = DTVApp.scanHint {
                Section {
                    Button { scanning = true } label: {
                        DTVSettingRow(icon: "qrcode.viewfinder", tint: DTVTheme.settingBlue, title: "扫电视上的二维码", subtitle: hint) { EmptyView() }
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("tvnow.scan")
                }
            }
            ForEach(finder.reachable) { tv in
                Section {
                    row(tv)
                    Button { remote = DTVRemoteTarget(tv: tv) } label: {
                        Label("打开遥控器", systemImage: "appletvremote.gen4")
                    }
                    .accessibilityIdentifier("tvnow.remote")
                } header: {
                    HStack {
                        Label("\(tv.name) · \(tv.host)", systemImage: "tv")
                        Spacer()
                        Menu {
                            Button("移除这台电视", systemImage: "trash", role: .destructive) { finder.forget(tv) }
                        } label: { Image(systemName: "ellipsis").frame(width: 44, height: 28) }
                        .accessibilityLabel("\(tv.name)的更多操作")
                    }
                }
            }
            ForEach(systemOnly) { d in
                Section {
                    Text("\(DTVApp.name)没在运行，可以控制整个电视").foregroundStyle(.secondary)
                    Button { remote = DTVRemoteTarget(device: d) } label: {
                        Label("打开遥控器", systemImage: "appletvremote.gen4")
                    }
                    .accessibilityIdentifier("tvnow.system")
                } header: { Label("\(d.name) · \(d.host)", systemImage: "tv") }
            }
            if finder.reachable.isEmpty, systemOnly.isEmpty {
                Section {
                    if finder.denied {
                        Text("没有本地网络权限，搜不到电视。去系统设置里给\(DTVApp.name)打开「本地网络」。")
                        Button("打开系统设置") {
                            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                        }
                    } else {
                        HStack(spacing: 12) { ProgressView(); Text("正在找电视…").foregroundStyle(.secondary) }
                            .accessibilityIdentifier("tvnow.searching")
                        if searchedLong {
                            Text("还没找到。在电视上打开\(DTVApp.name)，或用下面的「遥控其他安卓电视」。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                NavigationLink { DTVPickScreen() } label: { Label("遥控其他安卓电视", systemImage: "tv.badge.wifi") }
                    .accessibilityIdentifier("tvnow.other")
            } footer: { Text("电视没开\(DTVApp.name)、没装\(DTVApp.name)也能遥控，还能一键打开\(DTVApp.name)。电视要先打开 ADB 调试。") }
            Section {
                Button("手动填电视地址", systemImage: "keyboard") { address = ""; addingAddress = true }
                    .accessibilityIdentifier("tvnow.manual")
            } footer: { Text("电视要开着\(DTVApp.name)，并和手机在同一个 Wi‑Fi。搜不到时，照电视「手机遥控」里显示的地址填。") }
        }
        .navigationTitle("电视遥控器")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) {
            guard scenePhase == .active else { finder.stop(); return }
            while !Task.isCancelled {
                finder.start()   // 从遥控页返回时搜索已被停掉，这里接着搜
                await finder.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await system.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { searchedLong = true }
        }
        .onDisappear { finder.stop() }
        .navigationDestination(item: $remote) { DTVRemotePad(target: $0, finder: finder) }
        .modifier(DTVActionsHost(actions: actions))
        .modifier(DTVScanHost(text: $scanned) { text in Task { await connect(scanned: text) } })
        .onAppear { if let t = initialScan, !usedInitial { usedInitial = true; scanned = t } }
        .sheet(isPresented: $scanning) {
            DTVQRScanner { text in scanning = false; scanned = text }.ignoresSafeArea()
        }
        .alert("输入电视的遥控密码", isPresented: Binding(get: { locked != nil }, set: { if !$0 { locked = nil } }), presenting: locked) { tv in
            SecureField("遥控密码", text: $password)
            Button("取消", role: .cancel) {}
            Button("确定") {
                let p = password
                Task { do { try await finder.unlock(tv, password: p) } catch { message = error.localizedDescription } }
            }
        }
        .alert("电视地址", isPresented: $addingAddress) {
            TextField("192.168.1.20:8765", text: $address).keyboardType(.numbersAndPunctuation)
            Button("取消", role: .cancel) {}
            Button("连接") {
                let a = address
                Task { do { try await finder.add(address: a) } catch { message = error.localizedDescription } }
            }
        }
        .alert("没连上", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(message ?? "") }
    }

    /// 扫到遥控地址：连上直接进遥控器，设了密码就先问密码
    private func connect(scanned text: String) async {
        do {
            let tv = try await finder.add(address: text)
            switch finder.phases[tv.id] {
            case .locked: password = ""; locked = tv
            case .failed(let why): message = why
            default: remote = DTVRemoteTarget(tv: tv)
            }
        } catch { message = error.localizedDescription }
    }

    @ViewBuilder private func row(_ tv: DTVPaired) -> some View {
        switch finder.phases[tv.id] ?? .loading {
        case .loading:
            HStack(spacing: 12) { ProgressView(); Text("正在连接…").foregroundStyle(.secondary) }
        case .failed:
            HStack(spacing: 12) { ProgressView(); Text("正在重新连接…").foregroundStyle(.secondary) }
        case .locked:
            Button("输入遥控密码", systemImage: "lock") { password = ""; locked = tv }
        case .ready(let s) where s.active:
            DTVNowCard(status: s, client: finder.client(tv), actions: actions)
        case .ready(let s):
            Text(s.idleText).foregroundStyle(.secondary)
                .accessibilityIdentifier("tvnow.idle")
        }
    }
}

extension DTVStatus {
    var idleText: String {
        rest == true ? "电视在休息时段" : live == true ? "电视正在看直播" : DTVApp.idleText
    }
}
