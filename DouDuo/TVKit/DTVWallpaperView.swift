// 「电视壁纸」：扫一次 Aerial 的二维码，之后从手机相册直接传图片 / 视频到电视桌面，也能切换、删除。
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

@MainActor @Observable
final class DTVWallpaperModel {
    /// 从某台电视的页面进来时，只认这台；没连过就让用户扫它的码，不能拿别的电视顶上
    let target: String?
    var link: DTVAerialLink?
    var links = DTVAerialLink.all()
    var state: DTVAerialState?
    var error: String?
    var note: String?
    /// 正在传：文字 + 进度
    var sending: (text: String, progress: Double)?
    var loading = false
    /// 口令有没有交给电视上的抖多
    var handoff: String?
    var handing = false

    init(host: String? = nil) {
        target = host
        link = host.map { DTVAerialLink.find(host: $0) } ?? DTVAerialLink.load()
    }

    /// 换一台电视：上一台的壁纸列表先清掉，免得看混
    func pick(_ l: DTVAerialLink) async {
        guard sending == nil, l != link else { return }
        l.save(); links = DTVAerialLink.all()
        link = l; state = nil; error = nil; note = nil; handoff = nil
        await refresh()
    }

    func handOver() async {
        guard DTVApp.wallpaperHandoff, let link, !handing else { return }
        handing = true; defer { handing = false }
        do {
            try await DTVAerialHandoff.send(host: link.host, code: link.token)
            handoff = "已交给电视上的\(DTVApp.name)，电视端不用再输口令"
        } catch { handoff = "没交给电视：\(error.localizedDescription)" }
    }

    /// 自己传上去的（图片、视频），能删
    var mine: [DTVAerialState.Item] { state?.wallpapers.filter { $0.id.hasPrefix("photo:") || $0.id.hasPrefix("video:") } ?? [] }
    /// 轮播、实景航拍这类内置项
    var builtin: [DTVAerialState.Item] { state?.wallpapers.filter { !$0.id.hasPrefix("photo:") && !$0.id.hasPrefix("video:") } ?? [] }

    func connect(_ text: String) async {
        guard sending == nil else { return }
        guard let l = DTVAerialLink(text) else { error = "这不是 Aerial 的地址，应类似 http://192.168.1.20:8790/abcd2345/"; return }
        loading = true; error = nil; defer { loading = false }
        do {
            state = try await DTVAerialClient(link: l).state()
            l.save(); link = l; links = DTVAerialLink.all(); note = nil; handoff = nil
            if let target, target != l.host { error = "注意：刚扫到的是 \(l.host)，不是你选的 \(target)。接下来会传到 \(l.host)" }
        } catch { self.error = error.localizedDescription; return }
        await handOver()
    }

    func refresh() async {
        guard let link, sending == nil else { return }
        loading = true; defer { loading = false }
        await act { try await DTVAerialClient(link: link).state() }
    }

    func use(_ i: DTVAerialState.Item) async {
        guard let link else { return }
        await act { try await DTVAerialClient(link: link).select(i.id) }
    }

    func delete(_ i: DTVAerialState.Item) async {
        guard let link else { return }
        let c = DTVAerialClient(link: link)
        await act { i.id.hasPrefix("video:") ? try await c.deleteVideo(i.id) : try await c.deletePhoto(i.id) }
    }

    func forget() {
        if let link { DTVAerialLink.forget(link) }
        links = DTVAerialLink.all()
        link = target == nil ? DTVAerialLink.load() : nil
        state = nil; error = nil; note = nil; handoff = nil
    }

    private func act(_ job: () async throws -> DTVAerialState) async {
        error = nil
        let asked = link
        // 等结果的时候换了电视：这份结果作废
        do { let s = try await job(); if link == asked { state = s } }
        catch is CancellationError {} catch { if link == asked { self.error = error.localizedDescription } }
    }

    func send(_ items: [PhotosPickerItem], use: Bool) async {
        guard let link, sending == nil, !items.isEmpty else { return }
        let c = DTVAerialClient(link: link)
        error = nil; note = nil
        DTVScreenAwake.set("tv-wallpaper", true)
        defer { sending = nil; DTVScreenAwake.set("tv-wallpaper", false) }
        var ok = 0
        for (i, item) in items.enumerated() {
            let head = items.count > 1 ? "第 \(i + 1) / \(items.count) 个：" : ""
            sending = (head + "正在从相册读取…", 0)
            let report: @Sendable (Double) -> Void = { p in Task { @MainActor in
                if self.sending != nil { self.sending = (head + (p >= 1 ? "电视正在保存…" : "正在传到电视…"), p) }
            } }
            do {
                // 多选时只把最后一个设为当前壁纸
                let show = use && i == items.count - 1
                if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                    guard let m = try await item.loadTransferable(type: FCPickedMovie.self) else { throw DTVAerialError.refused }
                    defer { try? FileManager.default.removeItem(at: m.url) }
                    let ext = m.url.pathExtension.lowercased() == "mp4" ? "mp4" : "mov"
                    state = try await c.sendVideo(m.url, name: "手机视频 \(Self.stamp())\(items.count > 1 ? " \(i + 1)" : "").\(ext)", use: show, progress: report)
                } else {
                    guard let d = try await item.loadTransferable(type: Data.self), let jpg = Self.jpeg(d) else { throw DTVAerialError.refused }
                    state = try await c.sendPhoto(jpg, use: show, progress: report)
                }
                ok += 1
            } catch {
                self.error = (items.count > 1 ? "第 \(i + 1) 个没传成功：" : "没传成功：") + error.localizedDescription
                if (error as? DTVAerialError) != .refused { break }     // 连接 / 空间问题，后面的也传不了
            }
        }
        if ok > 0 { note = "已传到 \(link.label)，共 \(ok) 个" }
    }

    /// 粘贴的抖音链接：取无水印视频 / 图片，直接传到电视。图文最多 10 张，第一张设为当前壁纸
    @discardableResult
    func sendDouyin(_ text: String, use: Bool, whole: Bool) async -> Bool {
        guard let link, sending == nil else { return false }
        let c = DTVAerialClient(link: link)
        error = nil; note = nil; sending = ("正在读取抖音作品…", 0)
        DTVScreenAwake.set("tv-wallpaper", true)
        defer { sending = nil; DTVScreenAwake.set("tv-wallpaper", false) }
        func step(_ t: String) -> @Sendable (Double) -> Void {
            sending = (t, 0)
            return { p in Task { @MainActor in
                if let s = self.sending, s.text == t || t == Self.toTV { self.sending = (t == Self.toTV && p >= 1 ? "电视正在保存…" : t, p) }
            } }
        }
        var ok = 0
        do {
            let w = try await DTVDouyinLink.work(from: text)
            if let v = w.video {
                let raw = try await DTVDouyinLink.download(v, ext: "mp4", progress: step("正在下载抖音视频…"))
                defer { try? FileManager.default.removeItem(at: raw) }
                let wide = whole ? try await DTVDouyinLink.widenVideo(raw, progress: step("正在处理竖屏画面…")) : nil
                defer { if let wide { try? FileManager.default.removeItem(at: wide) } }
                let t = w.title.replacingOccurrences(of: "/", with: "-").prefix(20)
                state = try await c.sendVideo(wide ?? raw, name: "\(t.isEmpty ? "抖音视频 " + Self.stamp() : String(t)).mp4", use: use, progress: step(Self.toTV))
                ok = 1
            } else {
                for (i, u) in w.images.prefix(10).enumerated() {
                    let f = try await DTVDouyinLink.download(u, ext: "jpg", progress: step("正在下载第 \(i + 1) / \(min(10, w.images.count)) 张…"))
                    defer { try? FileManager.default.removeItem(at: f) }
                    guard var jpg = Self.jpeg(try Data(contentsOf: f)) else { throw DTVAerialError.refused }
                    if whole, let x = DTVDouyinLink.widenPhoto(jpg) { jpg = x }
                    state = try await c.sendPhoto(jpg, use: use && i == 0, progress: step(Self.toTV))
                    ok += 1
                }
            }
        } catch is CancellationError {} catch { self.error = "没传成功：" + error.localizedDescription }
        if ok > 0 { note = "已传到 \(link.label)，共 \(ok) 个" }
        return ok > 0
    }
    private static let toTV = "正在传到电视…"

    private static func stamp() -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "M月d日 HH.mm.ss"; return f.string(from: Date())
    }

    /// 相册原图多是 HEIC，老电视解不了：统一转 JPEG，长边不超过 3840
    nonisolated static func jpeg(_ d: Data) -> Data? {
        guard let img = UIImage(data: d), img.size.width > 0 else { return nil }
        let px = CGSize(width: img.size.width * img.scale, height: img.size.height * img.scale)
        let k = min(1, 3840 / max(px.width, px.height))
        let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = true
        let size = CGSize(width: (px.width * k).rounded(), height: (px.height * k).rounded())
        return UIGraphicsImageRenderer(size: size, format: f).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }.jpegData(compressionQuality: 0.9)
    }
}

struct DTVWallpaperView: View {
    /// 从「扫一扫」进来时带着扫到的地址
    var initialLink: String? = nil
    @State private var model: DTVWallpaperModel
    @State private var scanning = false
    @State private var manual = ""
    @State private var typing = false
    @State private var picks: [PhotosPickerItem] = []
    @AppStorage(DTVApp.key("tv.wallpaper.use")) private var useNow = true
    @AppStorage(DTVApp.key("tv.wallpaper.whole")) private var whole = true
    @State private var removing: DTVAerialState.Item?
    @State private var started = false

    /// host：从某台电视的页面进来，只看这一台
    init(initialLink: String? = nil, host: String? = nil) {
        self.initialLink = initialLink
        _model = State(initialValue: DTVWallpaperModel(host: host))
    }

    var body: some View {
        List {
            if model.link == nil { connectSections } else { tvSection; sendSection; listSections }
        }
        .scrollContentBackground(.hidden)
        .background(DTVTheme.groupedBackground)
        .navigationTitle("电视壁纸")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.refresh() }
        .task {
            guard !started else { return }
            started = true
            if let t = initialLink { await model.connect(t) } else { await model.refresh() }
        }
        .onChange(of: picks) { _, p in
            guard !p.isEmpty else { return }
            picks = []
            Task { await model.send(p, use: useNow) }
        }
        .sheet(isPresented: $scanning) {
            DTVQRScanner { text in scanning = false; Task { await model.connect(text) } }.ignoresSafeArea()
        }
        .alert("电视地址", isPresented: $typing) {
            TextField("http://192.168.1.20:8790/…", text: $manual).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("连接") { let t = manual; Task { await model.connect(t) } }
        } message: { Text("照电视「控制中心 → 个性化」里显示的地址填。") }
        .confirmationDialog("从电视上删除「\(removing?.title ?? "")」？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("删除", role: .destructive) { if let r = removing { removing = nil; Task { await model.delete(r) } } }
            Button("取消", role: .cancel) { removing = nil }
        }
    }

    /// 传到哪台电视：放最上面，传之前就能看见
    private var tvSection: some View {
        Section {
            ForEach(model.target == nil ? model.links : model.links.filter { $0 == model.link }, id: \.self) { l in
                Button { Task { await model.pick(l) } } label: {
                    HStack {
                        Label(l.label, systemImage: "tv").foregroundStyle(DTVTheme.textPrimary)
                        Spacer()
                        if l == model.link { Image(systemName: "checkmark").foregroundStyle(DTVTheme.accent).accessibilityLabel("已选中") }
                    }
                }
                .accessibilityIdentifier("dtv.wall.tv.\(l.host)")
            }
            if model.target == nil {
                Menu {
                    Button("扫电视上的二维码", systemImage: "qrcode.viewfinder") { scanning = true }
                    Button("手动输入地址", systemImage: "keyboard") { manual = ""; typing = true }
                } label: {
                    // 撑满整行：不然只有文字那一截能点
                    Label("连接另一台电视", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                    .accessibilityIdentifier("dtv.wall.addtv")
            }
        } header: { Text("传到哪台电视") }
        .disabled(model.sending != nil)
    }

    @ViewBuilder private var connectSections: some View {
        if let t = model.target {
            Section { Text("\(t) 这台电视还没连接。请扫这台电视上的二维码。").font(.subheadline).accessibilityIdentifier("dtv.wall.unlinked") }
        }
        Section {
            Button { scanning = true } label: {
                DTVSettingRow(icon: "qrcode.viewfinder", tint: DTVTheme.settingBlue, title: "扫电视上的二维码", subtitle: "电视：Aerial 控制中心 → 个性化") { EmptyView() }
            }
            .accessibilityIdentifier("dtv.wall.scan")
            if model.loading { ProgressView() }
            if let e = model.error { Text(e).font(.footnote).foregroundStyle(DTVTheme.accent).accessibilityIdentifier("dtv.wall.error") }
        } footer: {
            Text("只需扫一次，不用开 ADB。电视要先装好 Aerial 桌面，手机和电视在同一个 Wi‑Fi。如果电视上没显示二维码，可能是 HaloTV 占用了端口，先退出它再重新打开「个性化」。")
        }
        Section("手动输入") {
            HStack {
                TextField("http://192.168.1.20:8790/…", text: $manual)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("dtv.wall.address")
                Button("连接") { Task { await model.connect(manual) } }.disabled(manual.isEmpty || model.loading).accessibilityIdentifier("dtv.wall.connect")
            }
        }
    }

    private var sendSection: some View {
        Section {
            PhotosPicker(selection: $picks, maxSelectionCount: 10, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current) {
                DTVSettingRow(icon: "photo.badge.plus", tint: DTVTheme.settingGreen, title: "从相册选图片或视频", subtitle: "一次最多 10 个，横屏效果最好") { EmptyView() }
            }
            .disabled(model.sending != nil || model.state == nil)
            .accessibilityIdentifier("dtv.wall.pick")
            DTVSettingRow(icon: "link", tint: DTVTheme.settingBlue, title: "抖音链接", subtitle: "在抖音或抖多里复制链接，点右边粘贴") {
                PasteButton(payloadType: String.self) { t in
                    Task { @MainActor in await model.sendDouyin(t.joined(separator: "\n"), use: useNow, whole: whole) }
                }
                .labelStyle(.iconOnly).buttonBorderShape(.capsule).tint(DTVTheme.accent)     // 只用图标：文字由系统给，App 没声明中文时会是英文
                .disabled(model.sending != nil || model.state == nil)
                .accessibilityIdentifier("dtv.wall.paste")
            }
            Toggle("传完直接设为壁纸", isOn: $useNow).tint(DTVTheme.toggleOn)
            Toggle("抖音竖屏作品完整显示", isOn: $whole).tint(DTVTheme.toggleOn).accessibilityIdentifier("dtv.wall.whole")
            if let s = model.sending {
                VStack(alignment: .leading, spacing: 8) { Text(s.text).font(.subheadline); ProgressView(value: s.progress).tint(DTVTheme.accent) }
            }
            if let n = model.note { Label(n, systemImage: "checkmark.circle.fill").font(.subheadline).foregroundStyle(.green).accessibilityIdentifier("dtv.wall.note") }
            if let e = model.error { Text(e).font(.footnote).foregroundStyle(DTVTheme.accent).accessibilityIdentifier("dtv.wall.error") }
        } header: { Text("添加壁纸") } footer: { Text("视频会静音循环播放。传的时候请让\(DTVApp.name)留在前台。竖屏作品完整显示时，两侧用虚化画面补满；关掉则放大铺满，上下会被裁掉。") }
    }

    @ViewBuilder private var listSections: some View {
        if model.state == nil, model.loading { Section { ProgressView() } }
        if !model.mine.isEmpty { Section("我传的") { ForEach(model.mine) { item in
            row(item).swipeActions { Button("删除", role: .destructive) { removing = item } }
        } } }
        if !model.builtin.isEmpty { Section("Aerial 自带") { ForEach(model.builtin) { row($0) } } }
        Section {
            if DTVApp.wallpaperHandoff, let t = model.link?.token {
                LabeledContent("8 位口令") { Text(t).monospaced().textSelection(.enabled) }.accessibilityIdentifier("dtv.wall.code")
            }
            if DTVApp.wallpaperHandoff {
                Button("把口令交给电视上的\(DTVApp.name)") { Task { await model.handOver() } }
                    .disabled(model.handing).accessibilityIdentifier("dtv.wall.handoff")
            }
            if let h = model.handoff { Text(h).font(.footnote).foregroundStyle(DTVTheme.textSecondary).accessibilityIdentifier("dtv.wall.handoff.note") }
            Button("重新扫码") { scanning = true }.disabled(model.sending != nil)
            Button("断开这台电视", role: .destructive) { model.forget() }.disabled(model.sending != nil)
        }
    }

    private func row(_ i: DTVAerialState.Item) -> some View {
        Button { Task { await model.use(i) } } label: {
            HStack(spacing: 12) {
                if let link = model.link { DTVAerialThumb(link: link, id: i.id).id(link) }
                Text(i.title).foregroundStyle(DTVTheme.textPrimary).lineLimit(2)
                Spacer()
                if i.id == model.state?.selected { Image(systemName: "checkmark").foregroundStyle(DTVTheme.accent).accessibilityLabel("正在使用") }
            }
        }
        .disabled(model.sending != nil)
    }
}

private struct DTVAerialThumb: View {
    let link: DTVAerialLink
    let id: String
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            DTVTheme.surfaceHigh
            if let image { Image(uiImage: image).resizable().scaledToFill() }
        }
        .frame(width: 80, height: 45)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: id) { if image == nil, let d = await DTVAerialClient(link: link).thumbnail(id) { image = UIImage(data: d) } }
    }
}
