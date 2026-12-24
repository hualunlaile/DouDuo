// 电视遥控页：上面是电视端正在播的视频（点赞、收藏、转发），下面是遥控器。
// 连上网络调试就控制整个电视；没连上时，绑定过电视端的电视只能在电视端里操作。
import SwiftUI

struct DTVRemoteTarget: Hashable {
    var tv: DTVPaired?
    var device: DTVDevice?
}

struct DTVRemotePad: View {
    let target: DTVRemoteTarget
    let finder: DTVFinder
    @State private var system: DTVSystemRemote
    @State private var actions = DTVActions()
    /// 进后台前整机遥控连着，回来要接上
    @State private var resume = false
    @State private var note: String?
    @State private var askPassword = false
    @State private var password = ""
    @Environment(\.scenePhase) private var scenePhase

    init(target: DTVRemoteTarget, finder: DTVFinder) {
        self.target = target
        self.finder = finder
        let host = target.device?.host ?? target.tv?.host ?? ""
        _system = State(initialValue: DTVSystemRemote(device: target.device ?? DTVSystemRemote.known(host: host)
            ?? DTVDevice(name: target.tv?.name ?? "电视", host: host)))
    }

    /// 只连了网络调试的电视，打开电视端后会被搜到，这里自动对上
    private var tv: DTVPaired? {
        finder.devices.first { $0.id == target.tv?.id } ?? finder.devices.first { $0.host == system.device.host }
    }
    private var status: DTVStatus? {
        guard let tv, case .ready(let s) = finder.phases[tv.id] else { return nil }
        return s
    }
    /// 没连网络调试时，电视端在线才能按
    private var usable: Bool { system.ready || status != nil }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                nowPlaying
                systemCard
                Group {
                    dpad
                    HStack(spacing: 14) {
                        padKey("arrow.uturn.backward", "返回", "back")
                        padKey("house", system.ready ? "电视桌面" : "\(DTVApp.name)首页", "home")
                        padKey("line.3.horizontal", "菜单", "menu")
                    }
                    HStack(spacing: 14) {
                        padKey("speaker.slash", "静音", "mute")
                        padKey("speaker.minus", "音量-", "vol_down")
                        padKey("speaker.plus", "音量+", "vol_up")
                    }
                    if system.ready {
                        HStack(spacing: 14) {
                            padKey("power", "电源", "power")
                            padKey("play.tv", "打开\(DTVApp.name)", "app")
                        }
                    }
                }
                .disabled(!usable)
                .opacity(usable ? 1 : 0.4)
                if let text = note ?? system.notice {
                    Text(text).font(.footnote).foregroundStyle(DTVTheme.textSecondary).accessibilityIdentifier("tvpad.note")
                }
            }
            .padding(20)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .background(DTVTheme.groupedBackground)
        .navigationTitle(tv?.name ?? (system.title.isEmpty ? system.device.name : system.title))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // 没连过网络调试的等用户点，免得电视上突然弹授权框
            if target.device != nil || DTVSystemRemote.known(host: system.device.host) != nil { system.connect() }
        }
        .onDisappear { system.disconnect(); finder.stop() }
        .onChange(of: scenePhase) { _, now in
            // 后台里连接会被系统掐断：主动断开，回来再连
            if now == .background { resume = system.ready; system.disconnect() }
            else if now == .active, resume { resume = false; system.connect() }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { finder.stop(); return }
            while !Task.isCancelled {
                finder.start()
                if let tv { await finder.refresh(tv) }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
        .modifier(DTVActionsHost(actions: actions))
        .alert("输入电视的遥控密码", isPresented: $askPassword) {
            SecureField("遥控密码", text: $password)
            Button("取消", role: .cancel) {}
            Button("确定") {
                let p = password
                guard let tv else { return }
                Task { do { try await finder.unlock(tv, password: p); note = nil } catch { note = error.localizedDescription } }
            }
        }
    }

    // MARK: 正在播

    @ViewBuilder private var nowPlaying: some View {
        if let tv {
            VStack(alignment: .leading, spacing: 12) {
                switch finder.phases[tv.id] ?? .loading {
                case .loading:
                    HStack(spacing: 12) { ProgressView(); hint("正在看电视在播什么…") }
                case .failed(let why):
                    hint(system.ready ? "\(DTVApp.name) TV 没在运行，点下面的「打开\(DTVApp.name)」" : why)
                case .locked:
                    Button("输入遥控密码，查看正在播什么", systemImage: "lock") { password = ""; askPassword = true }
                case .ready(let s) where s.active:
                    DTVNowCard(status: s, client: finder.client(tv), actions: actions)
                    if s.controllable != false {
                        HStack(spacing: 10) {
                            ForEach(DTVApp.controls, id: \.self) { control(tv, s, $0) }
                        }
                    }
                case .ready(let s):
                    hint(s.idleText).accessibilityIdentifier("tvnow.idle")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14).background(DTVTheme.surface, in: .rect(cornerRadius: 14))
        } else if system.ready {
            hint("点「打开\(DTVApp.name)」，电视开始播放后这里会显示正在播的视频。")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14).background(DTVTheme.surface, in: .rect(cornerRadius: 14))
        }
    }

    private func hint(_ text: String) -> some View { Text(text).font(.subheadline).foregroundStyle(DTVTheme.textSecondary) }

    private func control(_ tv: DTVPaired, _ s: DTVStatus, _ c: DTVControl) -> some View {
        let action = c.rawValue, icon = c.icon(paused: s.paused == true), title = c.title(paused: s.paused == true)
        return Button {
            Task {
                do { try await finder.client(tv).control(action, version: s.version); note = nil; await finder.refresh(tv) }
                catch { note = error.localizedDescription }
            }
        } label: {
            Image(systemName: icon).font(.title3).foregroundStyle(DTVTheme.textPrimary)
                .frame(maxWidth: .infinity, minHeight: 44).background(DTVTheme.surfaceHigh, in: .rect(cornerRadius: 10))
        }
        .buttonStyle(.plain).accessibilityLabel(title).accessibilityIdentifier("tvpad.\(action)")
    }

    // MARK: 整机遥控

    private var systemCard: some View {
        HStack(alignment: .top, spacing: 12) {
            switch system.phase {
            case .off:
                cardText("现在只能控制\(DTVApp.name)", "打开后能控制整个电视。电视要先开 ADB 调试，第一次要在电视上点「允许」。")
                cardButton("控制整个电视")
            case .connecting:
                ProgressView()
                cardText("正在连接电视…", nil)
            case .approving:
                ProgressView()
                cardText("请看电视屏幕", "在「允许 USB 调试？」里勾选「始终允许」，再点「允许」。")
            case .ready:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                cardText("正在控制整个电视", nil)
            case .failed(let m):
                cardText(tv == nil ? "没连上电视" : "没连上，现在只能控制\(DTVApp.name)", m)
                cardButton("重试")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(DTVTheme.surface, in: .rect(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tvpad.system")
    }

    private func cardText(_ title: String, _ sub: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(DTVTheme.textPrimary)
            if let sub { Text(sub).font(.footnote).foregroundStyle(DTVTheme.textSecondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cardButton(_ title: String) -> some View {
        Button(title) { system.connect() }
            .font(.subheadline.weight(.semibold)).tint(DTVTheme.accent)
            .accessibilityIdentifier("tvpad.system.on")
    }

    // MARK: 按键

    private var dpad: some View {
        ZStack {
            Circle().fill(DTVTheme.surface).frame(width: 236, height: 236)
            VStack(spacing: 0) {
                arrow("chevron.up", "up", "上")
                HStack(spacing: 0) {
                    arrow("chevron.left", "left", "左")
                    Button { press("ok") } label: {
                        Text("OK").font(.headline).foregroundStyle(DTVTheme.textPrimary)
                            .frame(width: 84, height: 84).background(DTVTheme.surfaceHigh, in: Circle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("确认").accessibilityIdentifier("tvpad.key.ok")
                    arrow("chevron.right", "right", "右")
                }
                arrow("chevron.down", "down", "下")
            }
        }
    }

    private func arrow(_ icon: String, _ k: String, _ title: String) -> some View {
        Button { press(k) } label: {
            Image(systemName: icon).font(.title2.weight(.semibold)).foregroundStyle(DTVTheme.textPrimary)
                .frame(width: 76, height: 76).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(title).accessibilityIdentifier("tvpad.key.\(k)")
    }

    private func padKey(_ icon: String, _ title: String, _ k: String) -> some View {
        Button { press(k) } label: {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title3)
                Text(title).font(.caption)
            }
            .foregroundStyle(DTVTheme.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(DTVTheme.surface, in: .rect(cornerRadius: 14))
        }
        .buttonStyle(.plain).accessibilityLabel(title).accessibilityIdentifier("tvpad.key.\(k)")
    }

    /// 整机遥控连着就发给电视系统，否则发给电视端
    private func press(_ k: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        note = nil
        if system.ready, let key = DTVSystemRemote.Key(rawValue: k) { system.send(key); return }
        guard let tv else { return }
        Task { do { try await finder.client(tv).key(k) } catch { note = error.localizedDescription } }
    }
}

/// 不靠电视端，直接选一台开了 ADB 调试的安卓电视来遥控
struct DTVPickScreen: View {
    @State private var scanner = DTVScanner()
    @State private var finder = DTVFinder()
    @State private var recent = DTVRecent.load()
    @State private var address = ""
    @State private var addressError: String?
    @State private var open: DTVRemoteTarget?

    private var found: [DTVDevice] { scanner.devices.filter { d in !recent.contains { $0.host == d.host } } }

    var body: some View {
        List {
            if !recent.isEmpty {
                Section("最近连过") { ForEach(recent) { row($0) } }
            }
            Section {
                ForEach(found) { row($0) }
                if scanner.scanning {
                    HStack(spacing: 12) { ProgressView(); Text("正在找电视…").foregroundStyle(.secondary) }
                } else if found.isEmpty {
                    Text("没找到其他电视").foregroundStyle(.secondary)
                }
            } header: { Text("同一个 Wi‑Fi 里") }
            Section {
                TextField("电视 IP，例如 192.168.1.20", text: $address)
                    .keyboardType(.numbersAndPunctuation).autocorrectionDisabled()
                    .onSubmit(connect).accessibilityIdentifier("tvpick.address")
                Button("连接", action: connect).disabled(address.isEmpty).accessibilityIdentifier("tvpick.connect")
            } footer: {
                Text(addressError ?? "电视要先在「开发者选项」里打开 ADB 调试（有的叫 USB 调试或网络调试）。")
            }
        }
        .navigationTitle("遥控其他电视")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { recent = DTVRecent.load(); scanner.start() }
        .onDisappear { scanner.stop() }
        .navigationDestination(item: $open) { DTVRemotePad(target: $0, finder: finder) }
    }

    private func row(_ d: DTVDevice) -> some View {
        Button { open = DTVRemoteTarget(device: d) } label: {
            HStack {
                Label(d.name, systemImage: "tv").foregroundStyle(Color.primary)
                Spacer()
                Text(d.host).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    private func connect() {
        guard let d = dtvParseAddress(address) else { addressError = "地址不对，填电视的 IP，例如 192.168.1.20"; return }
        addressError = nil
        open = DTVRemoteTarget(device: d)
    }
}

/// 「正在播」下面的控制键；原值就是电视接口的 action
enum DTVControl: String {
    case previous, toggle, next, rewind, forward
    func icon(paused: Bool) -> String {
        switch self {
        case .previous: "backward.end.fill"
        case .toggle: paused ? "play.fill" : "pause.fill"
        case .next: "forward.end.fill"
        case .rewind: "gobackward.10"
        case .forward: "goforward.10"
        }
    }
    func title(paused: Bool) -> String {
        switch self {
        case .previous: "上一条"
        case .toggle: paused ? "播放" : "暂停"
        case .next: DTVApp.nextTitle
        case .rewind: "后退 10 秒"
        case .forward: "快进 10 秒"
        }
    }
}
