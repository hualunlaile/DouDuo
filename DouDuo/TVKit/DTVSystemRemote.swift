// 遥控整个电视：按键经网络调试（ADB）直接发给电视系统，桌面、设置、其他 App 都能操作，电视上不装电视端 也行。
// 一条连接一直开着连续发键；退出遥控页 / App 进后台就断开。
import Foundation

@MainActor @Observable
final class DTVSystemRemote {
    enum Phase: Equatable { case off, connecting, approving, ready, failed(String) }
    enum Key: String {
        case up, down, left, right, ok, back, home, menu, mute, power
        case volDown = "vol_down", volUp = "vol_up"
        /// 不是按键：把电视端 调到前台。安卓 10 起后台 App 不能自己跳到前台，要由系统来开
        case app
        /// Android KeyEvent 键值
        var code: Int {
            switch self {
            case .up: 19
            case .down: 20
            case .left: 21
            case .right: 22
            case .ok: 23
            case .back: 4
            case .home: 3
            case .menu: 82
            case .mute: 164
            case .power: 26
            case .volDown: 25
            case .volUp: 24
            case .app: 0
            }
        }
        var command: String {
            self == .app
                ? "monkey -p \(DTVApp.package.packageName) -c android.intent.category.LEANBACK_LAUNCHER --pct-syskeys 0 1"
                : "input keyevent \(code)"
        }
    }

    private(set) var phase: Phase = .off
    private(set) var title = ""
    /// 按键发出去了但没达到效果（比如电视上没装电视端）
    private(set) var notice: String?
    var ready: Bool { phase == .ready }

    let device: DTVDevice
    @ObservationIgnored private var session: DTVAdbSession?
    @ObservationIgnored private var queue: [Key] = []
    @ObservationIgnored private var pumping = false
    /// 每次连接 / 断开加一，旧连接晚到的结果直接作废
    @ObservationIgnored private var generation = 0

    init(device: DTVDevice) { self.device = device }

    /// 这台电视以前连过网络调试：可以直接自动连。没连过的要等用户点，免得电视上突然弹授权框
    static func known(host: String) -> DTVDevice? { DTVRecent.load().first { $0.host == host } }

    func connect() {
        guard phase != .connecting, phase != .approving, phase != .ready else { return }
        Task { await open() }
    }

    func disconnect() {
        generation += 1
        session?.close(); session = nil
        queue = []
        phase = .off
    }

    func send(_ key: Key) {
        // 连按最多攒 8 下，松手后不会没完没了地走
        guard ready, queue.count < 8 else { return }
        notice = nil
        queue.append(key)
        guard !pumping else { return }
        pumping = true
        Task { await pump(); pumping = false }
    }

    @discardableResult
    private func open() async -> Bool {
        generation += 1
        let g = generation
        session?.close()
        let s = DTVAdbSession(host: device.host, port: device.port)
        session = s
        phase = .connecting
        do {
            try await s.connect(onApproval: { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == g, self.phase == .connecting else { return }
                    self.phase = .approving
                }
            })
            guard g == generation else { s.close(); return false }
            title = s.info.title
            DTVRecent.remember(device, title: title)
            phase = .ready
            DTVApp.log("tvsys 已连上")
            return true
        } catch {
            s.close()
            guard g == generation else { return false }
            fail(error)
            return false
        }
    }

    private func pump() async {
        while !queue.isEmpty, ready {
            let key = queue.removeFirst()
            let g = generation
            do {
                try await inject(key)
            } catch DTVAdbError.closed where g == generation && key != .power {
                // 电视或 Wi‑Fi 把空闲连接断了：重连一次再发。电源键不重发，否则刚待机又被唤醒
                DTVApp.log("tvsys 连接断了，重连")
                guard await open() else { return }
                do { try await inject(key) } catch { fail(error); return }
            } catch {
                guard g == generation else { return }
                // 待机时电视断网很正常，不当成错误
                if key == .power { disconnect() } else { fail(error) }
                return
            }
        }
    }

    private func inject(_ key: Key) async throws {
        guard let session else { throw DTVAdbError.closed }
        let t0 = Date()
        let out = try await session.shell(key.command, timeout: key == .app ? 15 : 6)
        DTVApp.log("tvsys \(key.rawValue) \(Int(Date().timeIntervalSince(t0) * 1000))ms")
        if out.contains("INJECT_EVENTS") || out.contains("SecurityException") {
            throw DTVAdbError.failed("这台电视不允许用网络调试发按键")
        }
        if key == .app, !out.contains("Events injected") {
            DTVApp.log("tvsys 打开电视端没成功 \(out.prefix(120))")
            notice = out.contains("No activities found") ? "电视上还没装\(DTVApp.package.title)，先到「安装到电视」里装" : "电视没能打开\(DTVApp.name)，再试一次"
        }
    }

    private func fail(_ error: Error) {
        DTVApp.log("tvsys 失败 \(error)")
        session?.close(); session = nil
        queue = []
        phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
    }
}
