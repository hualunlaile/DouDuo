// 「壁纸广场」：看大家分享的壁纸，能存到手机，也能传到电视。自己上传的审核通过后公开；分享抖音链接不用审核。
import SwiftUI
import AVKit
import PhotosUI
import UniformTypeIdentifiers

struct DTVPlazaView: View {
    @State private var sort = "new"
    @State private var kind = ""
    @State private var shape = ""
    @State private var items: [DTVPlazaItem] = []
    @State private var page = 0
    @State private var more = false
    @State private var loading = false
    @State private var error: String?
    @State private var open: DTVPlazaItem?
    @State private var uploading = false
    @State private var sharing = false

    @State private var width: CGFloat = 0
    /// 首张放大：只看竖屏、或屏幕够宽（Duo 内屏、iPad）时不放大，不然一张就占满一屏
    private var hero: DTVPlazaItem? { shape != "tall" && width > 0 && width < 600 ? items.first : nil }

    private var query: String { sort + "|" + kind + "|" + shape }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if let error {
                    VStack(spacing: 10) { Text(error).foregroundStyle(DTVTheme.accent).multilineTextAlignment(.center); Button("重试") { Task { await load(reset: true) } } }
                        .font(.subheadline).padding(.top, 40).accessibilityIdentifier("dtv.plaza.error")
                } else if items.isEmpty, !loading {
                    Text(kind.isEmpty && shape.isEmpty ? "还没有壁纸，来传第一张吧" : "这个分类还没有壁纸").font(.subheadline).foregroundStyle(DTVTheme.textSecondary).padding(.top, 60)
                }
                if let hero { tile(hero, big: true) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                    ForEach(hero == nil ? items[...] : items.dropFirst()) { tile($0) }
                }
                if loading { ProgressView().padding() } else if more { Button("加载更多") { Task { await load(reset: false) } }.padding() }
            }
            .padding(16)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .safeAreaInset(edge: .bottom, spacing: 0) { dock }
        .background(DTVTheme.groupedBackground)
        .navigationTitle("壁纸广场")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                NavigationLink { DTVPlazaMineView() } label: { Image(systemName: "person.crop.rectangle.stack") }.accessibilityLabel("我上传的").accessibilityIdentifier("dtv.plaza.mine")
                Menu {
                    Button("上传图片或视频", systemImage: "photo.badge.plus") { uploading = true }.accessibilityIdentifier("dtv.plaza.upload")
                    Button("分享抖音链接", systemImage: "link") { sharing = true }.accessibilityIdentifier("dtv.plaza.share")
                } label: { Image(systemName: "plus") }.accessibilityLabel("添加壁纸").accessibilityIdentifier("dtv.plaza.add")
            }
        }
        .refreshable { await load(reset: true) }
        .task(id: query) { await load(reset: true) }
        .sheet(item: $open) { i in
            NavigationStack {
                DTVPlazaDetail(item: i) { new in if let k = items.firstIndex(where: { $0.id == new.id }) { items[k] = new } }
            }
        }
        .sheet(isPresented: $uploading) { NavigationStack { DTVPlazaUpload() } }
        .sheet(isPresented: $sharing) { NavigationStack { DTVPlazaShare { Task { await load(reset: true) } } } }
    }

    /// 浮在底部：类型直接点，排序和横竖收进「更多」；选过别的「更多」会点亮
    private var dock: some View {
        HStack(spacing: 0) {
            ForEach([("", "全部"), ("photo", "图片"), ("video", "视频"), ("douyin", "抖音")], id: \.0) { id, name in
                Button { kind = id } label: { chip(name, on: kind == id) }
                    .buttonStyle(.plain).accessibilityAddTraits(kind == id ? .isSelected : [])
            }
            Menu {
                Picker("排序", selection: $sort) { Text("最新").tag("new"); Text("最多使用").tag("downloads"); Text("最多赞").tag("likes") }.pickerStyle(.inline)
                Picker("横竖", selection: $shape) { Text("横竖都看").tag(""); Text("横屏").tag("wide"); Text("竖屏").tag("tall") }.pickerStyle(.inline)
            } label: { chip("更多", on: sort != "new" || !shape.isEmpty, arrow: true) }
                .buttonStyle(.plain).accessibilityIdentifier("dtv.plaza.more")
        }
        .padding(5)
        .modifier(DTVPlazaDockGlass())
        .dynamicTypeSize(...DynamicTypeSize.xLarge)     // 五个按钮要排在一行
        .padding(.vertical, 8)
    }

    private func chip(_ name: String, on: Bool, arrow: Bool = false) -> some View {
        HStack(spacing: 3) {
            Text(name)
            if arrow { Image(systemName: "chevron.up").font(.caption2) }
        }
        .font(.subheadline.weight(on ? .semibold : .regular)).lineLimit(1).fixedSize()
        .foregroundStyle(on ? DTVTheme.groupedBackground : DTVTheme.textPrimary)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(on ? DTVTheme.textPrimary : .clear, in: Capsule())
        .contentShape(Capsule())
    }

    private func tile(_ i: DTVPlazaItem, big: Bool = false) -> some View {
        Button { open = i } label: { cell(i, big: big) }.buttonStyle(.plain).accessibilityIdentifier("dtv.plaza.item")
    }

    /// 名字和次数压在封面上，作者进详情看；按「最多赞」排时次数换成赞
    private func cell(_ i: DTVPlazaItem, big: Bool) -> some View {
        DTVPlazaThumb(item: i, tall: shape == "tall")
            .overlay(alignment: .bottom) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    DTVPlazaName(item: i).font((big ? Font.headline : .subheadline).weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    Group {
                        if sort == "likes" { Label("\(i.likes)", systemImage: i.liked ? "heart.fill" : "heart") } else { Text("用过 \(i.downloads)") }
                    }
                    .font(.caption).monospacedDigit().fixedSize().opacity(0.85)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.bottom, 8).padding(.top, 26)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            }
            .overlay(alignment: .topLeading) { if i.isDouyin { badge(Text("抖音")) } }
            .overlay(alignment: .topTrailing) {
                if i.isVideo { badge(Label(i.duration > 0 ? "\(Int(i.duration.rounded())) 秒" : "视频", systemImage: "play.fill")) }
            }
            .clipShape(RoundedRectangle(cornerRadius: DTVTheme.radius))
    }

    private func badge(_ v: some View) -> some View {
        v.font(.caption2).foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 3).background(.black.opacity(0.55), in: Capsule()).padding(6)
    }

    private func load(reset: Bool) async {
        let q = query, p = reset ? 0 : page + 1
        loading = true
        do {
            let r = try await DTVPlaza.list(sort: sort, kind: kind, shape: shape, page: p)
            guard q == query, !Task.isCancelled else { return }
            let have = Set(reset ? [] : items.map(\.id))
            items = (reset ? [] : items) + r.items.filter { !have.contains($0.id) }
            page = p; more = r.more; error = nil
        } catch {
            guard q == query, !Task.isCancelled else { return }
            if reset { items = []; more = false }
            self.error = error.localizedDescription
        }
        loading = false
    }
}

/// 底部浮条的玻璃底；iOS 26 以下用磨砂
private struct DTVPlazaDockGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) { content.glassEffect(.regular, in: .capsule) } else { content.background(.ultraThinMaterial, in: Capsule()) }
    }
}

struct DTVPlazaThumb: View {
    let item: DTVPlazaItem
    /// 只看竖屏时格子也用竖的，不然封面只剩中间一条
    var tall = false
    @State private var image: UIImage?
    var body: some View {
        DTVTheme.surfaceHigh
            .aspectRatio(tall ? 9 / 16 : 16 / 9, contentMode: .fit)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill().allowsHitTesting(false) } else { Image(systemName: "photo").foregroundStyle(DTVTheme.textTertiary) } }
            .clipShape(RoundedRectangle(cornerRadius: DTVTheme.radius))
            .contentShape(Rectangle())      // 竖屏封面裁掉的部分不能接收点击，否则会盖住上面的分类
            .task(id: item.id) {
                image = item.linkOnly ? await DTVDouyinCovers.shared.image(item.link ?? "") : await DTVApp.image(DTVPlaza.url(item.thumb))
            }
    }
}

/// 只有链接的作品，标题也由本机取；取到之前先显示「抖音视频」
private struct DTVPlazaName: View {
    let item: DTVPlazaItem
    @State private var title = ""
    var body: some View {
        Text(title.isEmpty ? item.name : title)
            .task(id: item.id) { if item.linkOnly { title = await DTVDouyinCovers.shared.meta(item.link ?? "")?.title ?? "" } }
    }
}

// MARK: - 署名

/// 当前登录账号能用的署名；没登录就只能匿名
@MainActor @Observable final class DTVPlazaSign {
    private(set) var me: DTVPlazaAuthor?
    private(set) var loading = true

    func load() async {
        defer { loading = false }
        #if DEBUG
        if let n = ProcessInfo.processInfo.environment["DTV_PLAZA_SIGN"] { me = DTVPlazaAuthor(name: n, from: DTVApp.accountFrom, avatar: await DTVPlazaAuthor.face(ProcessInfo.processInfo.environment["DTV_PLAZA_FACE"])); return }
        #endif
        me = await DTVApp.plazaAuthor()
    }
}

private struct DTVPlazaSignSection: View {
    let sign: DTVPlazaSign
    /// 记住上次的选择；默认匿名
    @Binding var on: Bool
    let locked: Bool

    var body: some View {
        Section {
            Picker("署名", selection: Binding(get: { on && sign.me != nil }, set: { on = $0 })) {
                Text("匿名").tag(false)
                if let me = sign.me { Text("\(DTVApp.accountName) · \(me.name)").tag(true) }
            }
            .disabled(locked || sign.me == nil).accessibilityIdentifier("dtv.plaza.sign")
        } footer: {
            if sign.me != nil { Text("选\(DTVApp.accountName)账号后，所有人都能看到你的昵称和头像。") }
            else if !sign.loading { Text("登录\(DTVApp.accountName)账号后，可以选择显示自己的昵称和头像。") }
        }
    }
}

// MARK: - 详情

private struct DTVPlazaDetail: View {
    @State var item: DTVPlazaItem
    let onChange: (DTVPlazaItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var link = DTVAerialLink.load()
    @State private var links = DTVAerialLink.all()
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?
    @State private var full: UIImage?
    /// 抖音条目：打开时现取的作品；传电视走「电视壁纸」同一条通道
    @State private var work: DTVDouyinLink.Work?
    @State private var loadError: String?
    @State private var wall = DTVWallpaperModel()
    @State private var sending: (text: String, progress: Double)?
    /// 正在下载到手机，可以取消
    @State private var saving: Task<Void, Never>?
    @State private var note: String?
    @State private var error: String?
    @State private var asking = false
    @State private var copied = false
    /// 要在 App 里打开的抖音作品号
    @State private var watching: String?
    @AppStorage(DTVApp.key("tv.wallpaper.use")) private var useNow = true
    @AppStorage(DTVApp.key("tv.wallpaper.whole")) private var whole = true

    private var step: (text: String, progress: Double)? { sending ?? wall.sending }
    private var ratio: CGFloat {
        if item.linkOnly, let s = work?.size, s.width > 0, s.height > 0 { return s.width / s.height }
        return item.ratio
    }

    var body: some View {
        List {
            Section {
                preview.listRowInsets(EdgeInsets())
                if let loadError {
                    HStack { Text(loadError).foregroundStyle(DTVTheme.accent); Spacer(); Button("重试") { Task { await loadDouyin() } }.buttonStyle(.borderless) }
                        .font(.footnote).accessibilityIdentifier("dtv.plaza.loaderror")
                }
                HStack {
                    Button { Task { await like() } } label: { Label("\(item.likes)", systemImage: item.liked ? "heart.fill" : "heart").foregroundStyle(item.liked ? DTVTheme.accent : DTVTheme.textPrimary) }
                        .buttonStyle(.borderless).accessibilityIdentifier("dtv.plaza.like")
                    Spacer()
                    Text(item.info).font(.footnote).foregroundStyle(DTVTheme.textSecondary)
                }
                HStack(spacing: 8) {
                    Text(item.isDouyin ? "分享者" : "上传者").foregroundStyle(DTVTheme.textSecondary)
                    Spacer()
                    if item.signed {
                        if let a = item.avatar, !a.isEmpty {
                            AsyncImage(url: DTVPlaza.url(a)) { $0.resizable().scaledToFill() } placeholder: { DTVTheme.surfaceHigh }
                                .frame(width: 24, height: 24).clipShape(Circle())
                        }
                        Text(item.author ?? "").lineLimit(1)
                        Text(item.authorFrom).font(.caption).foregroundStyle(DTVTheme.textSecondary)
                    } else { Text("匿名") }
                }
                .font(.subheadline).accessibilityElement(children: .combine).accessibilityIdentifier("dtv.plaza.by")
            }
            if item.isDouyin { source }
            Section {
                Button("下载到手机") { save() }.disabled(step != nil).accessibilityIdentifier("dtv.plaza.save")
                if link == nil {
                    NavigationLink("先连接电视") { DTVWallpaperView() }.accessibilityIdentifier("dtv.plaza.link")
                } else {
                    if links.count > 1 {
                        Picker("传到哪台", selection: $link) { ForEach(links, id: \.self) { Text($0.label).tag(Optional($0)) } }
                            .disabled(step != nil).accessibilityIdentifier("dtv.plaza.tv")
                    } else if let link { LabeledContent("传到", value: link.label) }
                    Button("传到电视") { Task { await send() } }.disabled(step != nil).accessibilityIdentifier("dtv.plaza.send")
                    Toggle("传完直接设为壁纸", isOn: $useNow).tint(DTVTheme.toggleOn)
                    if item.isDouyin || item.form == "tall" { Toggle("竖屏作品完整显示", isOn: $whole).tint(DTVTheme.toggleOn) }
                }
                if let s = step {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(s.text).font(.subheadline)
                            if let saving { Spacer(); Button("取消") { saving.cancel() }.buttonStyle(.borderless).font(.subheadline).accessibilityIdentifier("dtv.plaza.savecancel") }
                        }
                        ProgressView(value: s.progress).tint(DTVTheme.accent)
                    }
                }
                if let note { Label(note, systemImage: "checkmark.circle.fill").font(.subheadline).foregroundStyle(.green).accessibilityIdentifier("dtv.plaza.note") }
                if let error { Text(error).font(.footnote).foregroundStyle(DTVTheme.accent).accessibilityIdentifier("dtv.plaza.senderror") }
            } footer: {
                if link == nil { Text("电视要先装好 Aerial 桌面，扫一次码就能连上。") }
                else if item.isDouyin { Text("作品由手机直接从抖音读取，不经过我们的服务器。作者删除或设为私密后就看不了了。") }
            }
            Section {
                Button("举报", role: .destructive) { asking = true }.accessibilityIdentifier("dtv.plaza.report")
            } footer: {
                Text((item.isDouyin ? "作品来自抖音，版权归原作者所有。" : "作品由用户上传，版权归原作者所有。") + "下载仅供个人欣赏，请勿转载或商用。如有侵权，请点「举报」，核实后会下架。")
                    .accessibilityIdentifier("dtv.plaza.rights")
            }
        }
        .navigationTitle(item.linkOnly && work?.title.isEmpty == false ? work?.title ?? "" : item.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() }.disabled(step != nil) } }
        .interactiveDismissDisabled(step != nil)
        .onAppear { links = DTVAerialLink.all(); if link.map({ !links.contains($0) }) ?? true { link = DTVAerialLink.load() }; player?.play() }
        .onChange(of: link) { _, l in l?.save() }
        .onDisappear { player?.pause() }
        .task {
            if item.isDouyin { if work == nil { await loadDouyin() } }
            else if item.isVideo { if player == nil { play(AVURLAsset(url: DTVPlaza.url(item.file))) } }
            else if full == nil { full = await DTVApp.image(DTVPlaza.url(item.file)) }
        }
        .modifier(DTVWorkHost(id: $watching))
        .onChange(of: watching) { _, id in if id == nil { player?.play() } else { player?.pause() } }
        .confirmationDialog("举报这张壁纸？", isPresented: $asking, titleVisibility: .visible) {
            Button("侵犯版权或肖像", role: .destructive) { Task { await report(copyright: true) } }
            Button("违规、广告或其他", role: .destructive) { Task { await report(copyright: false) } }
            Button("取消", role: .cancel) {}
        }
    }

    /// 抖音作品的出处：原作者、原链接
    private var source: some View {
        Section("作品出处") {
            HStack(spacing: 8) {
                Text("原作者").foregroundStyle(DTVTheme.textSecondary)
                Spacer()
                if let a = work?.avatar {
                    AsyncImage(url: a) { $0.resizable().scaledToFill() } placeholder: { DTVTheme.surfaceHigh }
                        .frame(width: 24, height: 24).clipShape(Circle())
                }
                if let work { Text(work.author.isEmpty ? "抖音没有提供" : "@" + work.author).lineLimit(1) }
                else { Text(loadError == nil ? "正在读取…" : "没读到").foregroundStyle(DTVTheme.textSecondary) }
            }
            .font(.subheadline).accessibilityElement(children: .combine).accessibilityIdentifier("dtv.plaza.origin")
            Button {
                UIPasteboard.general.string = item.link
                copied = true
                Task { try? await Task.sleep(for: .seconds(2)); copied = false }
            } label: {
                HStack(spacing: 8) {
                    Text(item.link ?? "").font(.footnote).foregroundStyle(DTVTheme.textSecondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(copied ? "已复制" : "复制链接").font(.subheadline).foregroundStyle(DTVTheme.accent).fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless).accessibilityIdentifier("dtv.plaza.copy")
            if DTVApp.playsDouyin, let id = item.link.flatMap(URL.init(string:)).flatMap(DTVDouyinLink.workID) {
                Button(item.isVideo ? "在\(DTVApp.name)里看原视频" : "在\(DTVApp.name)里看原图文", systemImage: "play.circle") { watching = id }
                    .disabled(step != nil).accessibilityIdentifier("dtv.plaza.watch")
            }
        }
    }

    @ViewBuilder private var preview: some View {
        // 竖屏作品限高，不然一屏只剩画面，看不到下面的按钮
        if let player { VideoPlayer(player: player).aspectRatio(ratio, contentMode: .fit).frame(maxHeight: 440).frame(maxWidth: .infinity).accessibilityIdentifier("dtv.plaza.player") }
        else if let full { Image(uiImage: full).resizable().aspectRatio(contentMode: .fit).frame(maxHeight: 440).frame(maxWidth: .infinity) }
        else { DTVPlazaThumb(item: item).overlay { if item.isDouyin, loadError == nil { ProgressView().tint(.white) } } }
    }

    private func play(_ a: AVURLAsset) {
        let p = AVQueuePlayer(); p.isMuted = true
        looper = AVPlayerLooper(player: p, templateItem: AVPlayerItem(asset: a))
        player = p; p.play()
    }

    private func loadDouyin() async {
        loadError = nil
        do {
            let w = try await DTVDouyinLink.work(from: item.link ?? "")
            work = w      // 播放器一出来就要用到画面比例
            if let v = w.video { play(DTVDouyinLink.asset(v)) }
            else if let u = w.images.first {
                let f = try await DTVDouyinLink.download(u, ext: "jpg") { _ in }
                defer { try? FileManager.default.removeItem(at: f) }
                full = UIImage(data: try Data(contentsOf: f))
            }
        } catch is CancellationError {} catch { loadError = error.localizedDescription }
    }

    private func like() async {
        do { (item.liked, item.likes) = try await DTVPlaza.like(item.id); onChange(item) } catch { self.error = error.localizedDescription }
    }

    private func report(copyright: Bool) async {
        do { try await DTVPlaza.report(item.id, copyright: copyright); error = nil; note = "已举报，我们会尽快处理" } catch { self.error = error.localizedDescription }
    }

    /// 原画质存进手机相册；抖音图文会存下全部图片
    private func save() {
        guard step == nil else { return }
        note = nil; error = nil; sending = ("正在准备…", 0)
        DTVScreenAwake.set("tv-plaza", true)
        saving = Task {
            var files: [URL] = []
            defer {
                for f in files { try? FileManager.default.removeItem(at: f) }
                sending = nil; saving = nil; DTVScreenAwake.set("tv-plaza", false)
            }
            func show(_ t: String) -> @Sendable (Double) -> Void {
                sending = (t, 0)
                return { p in Task { @MainActor in if sending?.text == t { sending = (t, p) } } }
            }
            do {
                try await DTVPlaza.askPhotos()
                var video = item.isVideo
                if item.isDouyin {
                    let w: DTVDouyinLink.Work
                    if let work { w = work } else { w = try await DTVDouyinLink.work(from: item.link ?? "") }
                    video = w.video != nil
                    let list = w.video.map { [$0] } ?? w.images
                    for (i, u) in list.enumerated() {
                        files.append(try await DTVDouyinLink.download(u, ext: video ? "mp4" : "jpg", progress: show(list.count > 1 ? "正在下载第 \(i + 1) / \(list.count) 张…" : "正在下载…")))
                    }
                } else { files.append(try await DTVPlaza.download(item, progress: show("正在下载…"))) }
                try Task.checkCancellation()
                sending = ("正在存到相册…", 1)
                try await DTVPlaza.saveToPhotos(files, video: video)
                note = files.count > 1 ? "\(files.count) 张已存到手机相册" : "已存到手机相册"
                if let n = await DTVPlaza.countDownload(item.id) { item.downloads = n; onChange(item) }
            } catch { if !Task.isCancelled { self.error = "没下载成功：" + error.localizedDescription } }
        }
    }

    private func send() async {
        guard let link, step == nil else { return }
        note = nil; error = nil
        if item.isDouyin {
            wall.link = link
            let ok = await wall.sendDouyin(item.link ?? "", use: useNow, whole: whole)
            error = wall.error
            guard ok else { return }
            note = (useNow ? "已设为壁纸：" : "已传到：") + link.label
            if let n = await DTVPlaza.countDownload(item.id) { item.downloads = n; onChange(item) }
            return
        }
        sending = ("正在下载…", 0)
        DTVScreenAwake.set("tv-plaza", true)
        defer { sending = nil; DTVScreenAwake.set("tv-plaza", false) }
        do {
            let f = try await DTVPlaza.download(item) { p in Task { @MainActor in if sending != nil { sending = ("正在下载…", p) } } }
            defer { try? FileManager.default.removeItem(at: f) }
            var wide: URL?
            if item.isVideo, whole {
                wide = try await DTVDouyinLink.widenVideo(f) { p in Task { @MainActor in if sending != nil { sending = ("正在处理竖屏画面…", p) } } }
            }
            defer { if let wide { try? FileManager.default.removeItem(at: wide) } }
            sending = ("正在传到电视…", 0)
            let report: @Sendable (Double) -> Void = { p in Task { @MainActor in if sending != nil { sending = (p >= 1 ? "电视正在保存…" : "正在传到电视…", p) } } }
            let c = DTVAerialClient(link: link)
            if item.isVideo {
                let name = item.name.replacingOccurrences(of: "/", with: "-")
                _ = try await c.sendVideo(wide ?? f, name: "\(name).mp4", use: useNow, progress: report)
            } else {
                let jpg = try Data(contentsOf: f)
                _ = try await c.sendPhoto(whole ? DTVDouyinLink.widenPhoto(jpg) ?? jpg : jpg, use: useNow, progress: report)
            }
            note = (useNow ? "已设为壁纸：" : "已传到：") + link.label
            if let n = await DTVPlaza.countDownload(item.id) { item.downloads = n; onChange(item) }
        } catch { self.error = "没传成功：" + error.localizedDescription }
    }
}

// MARK: - 分享抖音链接

private struct DTVPlazaShare: View {
    let onShared: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var shared: DTVPlazaItem?
    @State private var existed = false
    @State private var error: String?
    @State private var sign = DTVPlazaSign()
    @AppStorage(DTVApp.key("plaza.sign.on")) private var signOn = false

    var body: some View {
        List {
            Section {
                DTVSettingRow(icon: "link", tint: DTVTheme.settingBlue, title: "抖音链接", subtitle: "在抖音或抖多里复制链接，点右边粘贴") {
                    PasteButton(payloadType: String.self) { t in Task { @MainActor in await share(t.joined(separator: "\n")) } }
                        .labelStyle(.iconOnly).buttonBorderShape(.capsule).tint(DTVTheme.accent)
                        .disabled(working).accessibilityIdentifier("dtv.plaza.paste")
                }
                if working { HStack(spacing: 10) { ProgressView(); Text("正在确认作者是否开放下载并分享…").font(.subheadline) } }
                if let error { Text(error).font(.footnote).foregroundStyle(DTVTheme.accent).accessibilityIdentifier("dtv.plaza.shareerror") }
            } footer: { Text("只能分享作者开放了下载的作品，AI 作品也一样。不用审核，分享后所有人都能看到。服务器只保存链接，封面和视频由观看的手机直接从抖音读取。请只分享公开且适合当壁纸的作品。如涉及侵权或违规，我们会下架。") }
            DTVPlazaSignSection(sign: sign, on: $signOn, locked: working)
            if let i = shared {
                Section {
                    DTVPlazaThumb(item: i).listRowInsets(EdgeInsets())
                    DTVPlazaName(item: i).lineLimit(2)
                    Label(existed ? "广场里已经有这个作品了" : "已分享到广场", systemImage: "checkmark.circle.fill").font(.subheadline).foregroundStyle(.green).accessibilityIdentifier("dtv.plaza.shared")
                }
            }
        }
        .task { await sign.load() }
        .navigationTitle("分享抖音链接")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(shared == nil ? "取消" : "完成") { dismiss() }.disabled(working) } }
        .interactiveDismissDisabled(working)
    }

    private func share(_ text: String) async {
        guard !working else { return }
        working = true; error = nil; shared = nil
        defer { working = false }
        do {
            // 手机先读一遍：确认作品能看，也分清是视频还是图文
            let w = try await DTVDouyinLink.work(from: text)
            let r = try await DTVPlaza.share(text, video: w.video != nil, author: signOn ? sign.me : nil, size: w.size); (shared, existed) = (r.item, r.existed); onShared() } catch { self.error = error.localizedDescription }
    }
}

// MARK: - 上传

private struct DTVPlazaUpload: View {
    @Environment(\.dismiss) private var dismiss
    @State private var pick: PhotosPickerItem?
    @State private var ready: DTVPlaza.Ready?
    @State private var name = ""
    @State private var mine = false
    @State private var working: (text: String, progress: Double?)?
    @State private var error: String?
    @State private var done = false
    @State private var sign = DTVPlazaSign()
    @AppStorage(DTVApp.key("plaza.sign.on")) private var signOn = false

    var body: some View {
        List {
            if done {
                Section {
                    Label("已提交，等待审核", systemImage: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("dtv.plaza.submitted")
                } footer: { Text("审核通过后会出现在广场里，进度在「我上传的」里看。") }
            } else {
                Section {
                    if let ready, let img = UIImage(data: ready.thumb) {
                        Image(uiImage: img).resizable().scaledToFit().listRowInsets(EdgeInsets())
                        Text(ready.info).font(.footnote).foregroundStyle(DTVTheme.textSecondary)
                    }
                    PhotosPicker(selection: $pick, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current) { Text(ready == nil ? "从相册选图片或视频" : "换一个") }
                        .disabled(working != nil).accessibilityIdentifier("dtv.plaza.pick")
                } footer: { Text("横屏竖屏都收，长边至少 1280；视频不限时长和大小，按原画质上传，声音也会保留。拍摄地点等信息不会上传。") }
                Section { TextField("给壁纸起个名字（最多 20 字）", text: $name).accessibilityIdentifier("dtv.plaza.name") }
                DTVPlazaSignSection(sign: sign, on: $signOn, locked: working != nil)
                Section {
                    Toggle("这是我自己拍的、做的，或已获授权", isOn: $mine).tint(DTVTheme.toggleOn).accessibilityIdentifier("dtv.plaza.own")
                    Button("提交审核") { Task { await submit() } }.disabled(ready == nil || !mine || working != nil).accessibilityIdentifier("dtv.plaza.submit")
                    if let w = working { VStack(alignment: .leading, spacing: 8) { Text(w.text).font(.subheadline); if let p = w.progress { ProgressView(value: p).tint(DTVTheme.accent) } else { ProgressView() } } }
                    if let error { Text(error).font(.footnote).foregroundStyle(DTVTheme.accent).accessibilityIdentifier("dtv.plaza.uperror") }
                } footer: { Text("提交的壁纸会存到开发者的服务器，通过后所有人都能看到和使用。") }
            }
        }
        .task { await sign.load() }
        .navigationTitle("上传壁纸")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(done ? "完成" : "取消") { dismiss() }.disabled(working != nil) } }
        .interactiveDismissDisabled(working != nil)
        .onChange(of: pick) { _, p in if let p { pick = nil; Task { await prepare(p) } } }
        .onDisappear { clear() }
    }

    private func clear() { ready?.delete(); ready = nil }

    private func prepare(_ p: PhotosPickerItem) async {
        clear(); error = nil; working = ("正在从相册读取…", nil)
        defer { working = nil }
        do {
            if p.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                guard let m = try await p.loadTransferable(type: FCPickedMovie.self) else { throw DTVPlaza.Failure(errorDescription: "视频读不出来，换一段试试") }
                defer { try? FileManager.default.removeItem(at: m.url) }
                ready = try await DTVPlaza.prepareVideo(m.url) { v in Task { @MainActor in if working != nil { working = ("正在处理视频…", v) } } }
            } else {
                guard let d = try await p.loadTransferable(type: Data.self) else { throw DTVPlaza.Failure(errorDescription: "图片读不出来，换一张试试") }
                ready = try DTVPlaza.preparePhoto(d)
            }
        } catch { self.error = error.localizedDescription }
    }

    private func submit() async {
        guard let r = ready, working == nil else { return }
        error = nil; working = ("正在上传…", 0)
        DTVScreenAwake.set("tv-plaza-up", true)
        defer { working = nil; DTVScreenAwake.set("tv-plaza-up", false) }
        do {
            try await DTVPlaza.upload(r, name: name, author: signOn ? sign.me : nil) { v in Task { @MainActor in if working != nil { working = ("正在上传…", v) } } }
            clear(); done = true
        } catch { self.error = error.localizedDescription }
    }
}

// MARK: - 我上传的

struct DTVPlazaMineView: View {
    @State private var items: [DTVPlazaItem] = []
    @State private var loading = true
    @State private var error: String?
    @State private var removing: DTVPlazaItem?

    var body: some View {
        List {
            if let error { Text(error).font(.footnote).foregroundStyle(DTVTheme.accent) }
            else if items.isEmpty { if loading { ProgressView() } else { Text("还没有上传过").foregroundStyle(DTVTheme.textSecondary) } }
            ForEach(items) { i in
                HStack(spacing: 12) {
                    Group {
                        if i.status == "live" { DTVPlazaThumb(item: i) }
                        else { DTVTheme.surfaceHigh.aspectRatio(16 / 9, contentMode: .fit).overlay { Image(systemName: i.isVideo ? "film" : "photo").foregroundStyle(DTVTheme.textTertiary) }.clipShape(RoundedRectangle(cornerRadius: DTVTheme.radiusSmall)) }
                    }
                    .frame(width: 96)
                    VStack(alignment: .leading, spacing: 3) {
                        DTVPlazaName(item: i).lineLimit(1)
                        Text(state(i)).font(.caption).foregroundStyle(i.status == "live" ? .green : DTVTheme.textSecondary)
                    }
                }
                .swipeActions { Button("删除", role: .destructive) { removing = i } }
            }
        }
        .navigationTitle("我上传的")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
        .confirmationDialog("删除「\(removing?.name ?? "")」？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("从广场删除", role: .destructive) { if let r = removing { removing = nil; Task { do { try await DTVPlaza.remove(r.id); await load() } catch { self.error = error.localizedDescription } } } }
            Button("取消", role: .cancel) { removing = nil }
        } message: { Text("已经传到电视上的不受影响。") }
    }

    private func state(_ i: DTVPlazaItem) -> String {
        let why = i.reason.flatMap { $0.isEmpty ? nil : "：" + $0 } ?? ""
        switch i.status {
        case "live": return "已公开 · 赞 \(i.likes) · 使用 \(i.downloads)"
        case "rejected": return "没通过" + why
        case "hidden": return "已下架" + why
        default: return "等待审核" + why
        }
    }

    private func load() async {
        loading = true; defer { loading = false }
        do { items = try await DTVPlaza.mine(); error = nil } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }
}
