// 「电视桌面」：选一台电视 → 看 Aerial 装没装 → 安装 / 更新官方最新版、设为默认桌面、恢复原桌面。
// 安装和设为默认桌面分两步；每个动作单独连一次电视，做完就断开。
import SwiftUI

@MainActor @Observable
final class DTVDesktopModel {
    enum Phase: Equatable { case idle, approving, working(String, Double?), ready, failed(String) }
    var phase: Phase = .idle
    var tv: DTVDevice?
    var title = ""
    var status: DTVAerialStatus?
    var latest: String?
    /// 上一个动作的结果
    var note: String?

    /// 已经在改电视上的东西，不能中途退出；连接、等授权、只看状态时随时能走
    private(set) var locked = false
    @ObservationIgnored private var session: DTVAdbSession?
    /// 每次动作 / 取消加一，旧连接晚到的结果作废
    @ObservationIgnored private var generation = 0

    var busy: Bool { switch phase { case .approving, .working: true; default: false } }
    var needsUpdate: Bool {
        guard let v = status?.installed, status?.lite == false, let latest else { return false }
        return v.replacingOccurrences(of: "-guard", with: "").compare(latest, options: .numeric) == .orderedAscending
    }

    func open(_ d: DTVDevice) {
        tv = d; title = d.name; status = nil; note = nil
        run("正在连接电视…", changes: false) { _ in nil }
    }
    /// 放弃这次连接，回到选电视
    func cancel() {
        guard busy, !locked else { return }
        generation += 1
        session?.close(); session = nil
        DTVScreenAwake.set("tv-desktop", false)
        phase = .idle; tv = nil; status = nil; note = nil
    }
    func close() { guard !busy else { return }; tv = nil; status = nil; note = nil; phase = .idle }

    func install() {
        run("正在查询官方最新版本…") { [weak self] setup in
            let v = try await DTVAerial.latestVersion()
            let st = try await setup.status()
            let got = try await setup.install(st, latest: v, onDownload: { p in
                Task { @MainActor in self?.step("正在从 Aerial 官网下载 \(v)…", p) }
            }, onPush: { p in
                Task { @MainActor in self?.step(p >= 1 ? "电视正在安装…" : "正在把安装包传到电视…", p) }
            })
            if !st.lite, st.sdk >= 24 {
                self?.step("装好了，正在让它在电视上更流畅（约半分钟）…", nil)
                await setup.optimize()
            }
            return "已装好 Aerial \(got)，并在电视上打开了。"
        }
    }

    func takeOver() {
        run("正在设为默认桌面…") { setup in
            switch try await setup.takeOver() {
            case .home: "设好了，按遥控器主页键就会回到 Aerial。"
            case .homeGuard: "设好了。这台电视的系统锁定了自家桌面，由 Aerial 的桌面守护切回来，按主页键时可能会闪一下原桌面。"
            case .choose: "请在电视上按一下主页键，选 Aerial Lite，再选「始终」。"
            }
        }
    }

    func restore(uninstall: Bool) {
        run("正在恢复原来的桌面…") { setup in
            let home = try await setup.restore(uninstall: uninstall)
            if home.hasPrefix(DTVAerial.package) { return "电视仍把 Aerial 当默认桌面，请重启电视后再看一次。" }
            return uninstall ? "已恢复原来的桌面，并卸载了 Aerial。" : "已恢复原来的桌面，Aerial 还在应用列表里。"
        }
    }

    private func step(_ text: String, _ p: Double?) { if case .working = phase { phase = .working(text, p) } }

    private func run(_ text: String, changes: Bool = true, _ job: @escaping @MainActor (DTVAerialSetup) async throws -> String?) {
        guard !busy, let tv else { return }
        phase = .working(text, nil); note = nil
        DTVScreenAwake.set("tv-desktop", true)
        generation += 1
        let g = generation
        let s = DTVAdbSession(host: tv.host, port: tv.port)
        session = s
        Task {
            defer {
                s.close()
                if g == generation { session = nil; locked = false; DTVScreenAwake.set("tv-desktop", false) }
            }
            do {
                try await s.connect(onApproval: { Task { @MainActor in
                    if self.generation == g, case .working = self.phase, !self.locked { self.phase = .approving }
                } })
                guard g == generation else { return }
                locked = changes
                phase = .working(text, nil)
                title = s.info.title
                DTVRecent.remember(tv, title: title)
                let setup = DTVAerialSetup(s: s)
                let done = try await job(setup)
                guard g == generation else { return }
                locked = false
                phase = .working("正在读取电视状态…", nil)
                let st = try await setup.status()
                guard g == generation else { return }
                status = st
                if latest == nil { latest = try? await DTVAerial.latestVersion() }
                guard g == generation else { return }
                note = done
                phase = .ready
            } catch {
                guard g == generation else { return }
                DTVApp.log("tvdesk 失败 \(error)")
                phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }
}

struct DTVDesktopView: View {
    @State private var model = DTVDesktopModel()
    @State private var scanner = DTVScanner()
    @State private var recent = DTVRecent.load()
    @State private var manual = ""
    @State private var manualError: String?
    @State private var askTakeOver = false
    @State private var askRestore = false

    var body: some View {
        List {
            Section {
                DTVSettingRow(icon: "sparkles.tv.fill", tint: DTVTheme.settingBlue, title: "Aerial 电视桌面",
                             subtitle: "无广告的开源电视桌面，支持动态壁纸和屏保") { EmptyView() }
                Link("查看开源项目", destination: URL(string: "https://github.com/pengchujin/aerial-tv")!).font(.subheadline)
            } footer: {
                Text("由第三方开发者 pengchujin 开发（MIT 许可），不是\(DTVApp.name)的产品。\(DTVApp.name)每次从它的官网下载最新版，核对官方签名后再装到电视。")
            }
            if model.tv == nil { pickSections } else { tvSection }
        }
        .scrollContentBackground(.hidden)
        .background(DTVTheme.groupedBackground)
        .navigationTitle("电视桌面")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.locked)      // 改到一半别退出，电视会停在中间状态
        .interactiveDismissDisabled(model.locked)
        .onAppear { if model.tv == nil { scanner.start() } }
        .onDisappear { scanner.stop(); model.cancel() }
        .confirmationDialog("把 Aerial 设为默认桌面？", isPresented: $askTakeOver, titleVisibility: .visible) {
            Button("设为默认桌面") { model.takeOver() }
            Button("取消", role: .cancel) {}
        } message: { Text("会给 Aerial 开启桌面守护和通知使用权。原来的桌面不会删除，随时可以在这里恢复。各品牌限制不同，不保证每台电视都能成功。") }
        .confirmationDialog("恢复电视原来的桌面？", isPresented: $askRestore, titleVisibility: .visible) {
            Button("恢复，保留 Aerial") { model.restore(uninstall: false) }
            Button("恢复并卸载 Aerial", role: .destructive) { model.restore(uninstall: true) }
            Button("取消", role: .cancel) {}
        } message: { Text("卸载会同时删掉传到电视上的壁纸。") }
    }

    // MARK: 选电视

    @ViewBuilder private var pickSections: some View {
        Section {
            ForEach(scanner.devices) { row($0) }
            if scanner.devices.isEmpty {
                HStack(spacing: 10) {
                    if scanner.scanning { ProgressView() }
                    Text(scanner.scanning ? "正在局域网里找电视…" : "没找到电视。确认电视已打开 ADB 调试，或在下面输入电视 IP")
                        .font(.footnote).foregroundStyle(DTVTheme.textSecondary)
                }
            }
        } header: {
            HStack { Text("选一台电视"); Spacer(); Button("重新扫描") { scanner.start() }.font(.footnote).disabled(scanner.scanning) }
        } footer: { Text("电视要先打开 ADB 调试，方法见「安装到电视」里的教程。") }
        let extra = recent.filter { r in !scanner.devices.contains { $0.id == r.id } }
        if !extra.isEmpty { Section("最近连过") { ForEach(extra) { row($0) } } }
        Section("手动输入电视 IP") {
            HStack {
                TextField("例如 192.168.1.20", text: $manual)
                    .keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("dtv.desk.ip")
                    .onSubmit(connectManual)
                Button("连接", action: connectManual).disabled(manual.isEmpty).accessibilityIdentifier("dtv.desk.connect")
            }
            if let manualError { Text(manualError).font(.caption).foregroundStyle(DTVTheme.accent) }
        }
    }

    private func row(_ tv: DTVDevice) -> some View {
        Button { model.open(tv) } label: {
            DTVSettingRow(icon: "tv", tint: DTVTheme.settingGray, title: tv.name, subtitle: tv.host) {
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(DTVTheme.textTertiary)
            }
        }
        .accessibilityIdentifier("dtv.desk.device.\(tv.host)")
    }

    private func connectManual() {
        guard let tv = dtvParseAddress(manual) else { manualError = "IP 格式不对，应类似 192.168.1.20"; return }
        manualError = nil
        model.open(tv)
    }

    // MARK: 这台电视

    @ViewBuilder private var tvSection: some View {
        Section {
            DTVSettingRow(icon: "tv.fill", tint: DTVTheme.settingBlue, title: model.title, subtitle: model.tv?.host) { EmptyView() }
            if let st = model.status {
                LabeledContent("Aerial", value: st.installed.map { "已安装 \($0)" } ?? "未安装").accessibilityIdentifier("dtv.desk.installed")
                if let v = model.latest, !st.lite { LabeledContent("官方最新版", value: v) }
                LabeledContent("默认桌面", value: st.takenOver ? "Aerial" : "电视原来的桌面").accessibilityIdentifier("dtv.desk.home")
            }
            switch model.phase {
            case .approving:
                wait("请看电视屏幕：在「允许 USB 调试？」里勾选「始终允许」，再点「允许」", nil)
            case .working(let text, let p):
                wait(text, p)
            case .failed(let msg):
                Label(msg, systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(DTVTheme.accent)
                    .accessibilityIdentifier("dtv.desk.error")
            default:
                if let n = model.note { Label(n, systemImage: "checkmark.circle.fill").font(.subheadline).foregroundStyle(.green).accessibilityIdentifier("dtv.desk.note") }
            }
        }
        if model.busy, !model.locked {
            Section {
                Button("取消，换一台电视") { model.cancel(); recent = DTVRecent.load(); scanner.start() }.accessibilityIdentifier("dtv.desk.cancel")
            } footer: {
                if model.phase == .approving { Text("电视上没弹窗？按遥控器「确定」键唤醒屏幕，再取消重连一次。") }
            }
        }
        if !model.busy {
            Section {
                if let st = model.status {
                    if st.installed == nil {
                        Button("安装官方最新版") { model.install() }.accessibilityIdentifier("dtv.desk.install")
                    } else {
                        if model.needsUpdate { Button("更新到 \(model.latest ?? "最新版")") { model.install() }.accessibilityIdentifier("dtv.desk.update") }
                        if !st.takenOver { Button("设为默认桌面") { askTakeOver = true }.accessibilityIdentifier("dtv.desk.takeover") }
                        NavigationLink("添加壁纸") { DTVWallpaperView(host: model.tv?.host) }.accessibilityIdentifier("dtv.desk.wallpaper")
                        Button(st.takenOver ? "恢复原来的桌面" : "恢复设置 / 卸载 Aerial", role: .destructive) { askRestore = true }.accessibilityIdentifier("dtv.desk.restore")
                    }
                } else if let tv = model.tv {
                    Button("重试") { model.open(tv) }
                }
                Button("换一台电视") { model.close(); recent = DTVRecent.load(); scanner.start() }
            }
        }
    }

    private func wait(_ text: String, _ p: Double?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                if p == nil { ProgressView() }
                Text(text).font(.subheadline).foregroundStyle(DTVTheme.textPrimary)
            }
            if let p { ProgressView(value: p).tint(DTVTheme.accent) }
        }
    }
}
