import SwiftUI
import PhotosUI
import AVFoundation
import UniformTypeIdentifiers

// 反馈中心（GuoDuo / DouDuo 共用文件，两边保持一致；每个 App 只在 FCFeedbackApp.swift 里配名称 / 颜色 / 日志）
// 问题反馈：描述 + 机型 / 系统（自动填好可改）+ 截图 / 视频（>10MB 自动压缩）+ 操作日志
// 提交到 oneduo.app/api/feedback，返回编号 + 查询 token 存本机；「我的反馈」凭它们到 /api/feedback-status 查进度，
// 「暂时没能复现」时可以 /api/feedback-more 补充说明 / 截图 / 视频。

// MARK: - 设备信息（只读机型代号和系统版本，不碰任何个人信息）

enum FCDeviceInfo {
    static var identifier: String {
        #if targetEnvironment(simulator)
        if let s = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return s }
        #endif
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
    static var model: String { FCDeviceNames.table[identifier] ?? identifier }
    static var system: String { "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)" }
    static var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(FCFeedbackApp.name) \(v) (\(b))"
    }
}

// MARK: - 我的反馈（本机记录 + 远端进度）

struct FCFeedbackRecord: Codable, Identifiable, Hashable {
    let id: String
    var token: String?
    let date: Date
    let kind: String
    let text: String
    let device: String
    let system: String
    let version: String
    let images: Int
    let videoBytes: Int?
    let logAttached: Bool
    var status: Status
    var reply: String?
    var fixedIn: String?
    var updatedAt: String?
    /// 状态变了用户还没点开看
    var unread: Bool? = false
    var supplements: Int? = 0
    var stage: String? = nil
    var stageAt: String? = nil
    var stages: [FCFeedbackStageEvent]? = nil
    var ticket: String? = nil

    enum Status: String, Codable, CaseIterable {
        case received, working, cannotReproduce = "cannot_reproduce", fixed, closed
        var label: String {
            switch self {
            case .received: "已收到"
            case .working: "处理中"
            case .cannotReproduce: "暂时没能复现"
            case .fixed: "已修复"
            case .closed: "已关闭"
            }
        }
        var tint: Color {
            switch self {
            case .received: FCFeedbackApp.textSecondary
            case .working: .blue
            case .cannotReproduce: .orange
            case .fixed: .green
            case .closed: FCFeedbackApp.textTertiary
            }
        }
        // 旧版本地记录存的是中文
        init(from decoder: Decoder) throws {
            let s = try decoder.singleValueContainer().decode(String.self)
            self = Status(rawValue: s) ?? Status.allCases.first { $0.label == s } ?? .received
        }
    }
}

struct FCFeedbackStageEvent: Codable, Hashable { let stage: String; let at: String }

enum FCFeedbackStage {
    static let main = ["review", "investigating", "merge_pending", "merged", "released"]
    static func label(_ s: String) -> String {
        switch s {
        case "review": "待审查"
        case "investigating": "调查中"
        case "merge_pending": "待合并"
        case "merged": "已合并"
        case "released": "已发布"
        case "no_fix": "暂未定位"
        case "closed": "已关闭"
        default: s
        }
    }
    static func hint(_ s: String) -> String {
        switch s {
        case "review": "开发者还没开始看，排队中"
        case "investigating": "开发者正在查原因、改代码"
        case "merge_pending": "已经改好，等开发者审核代码"
        case "merged": "修复已进主线，会带在下一个版本里"
        case "released": "带着修复的新版本已发布，更新后就好"
        case "no_fix": "暂时没找到原因，补充录屏能帮大忙"
        case "closed": "这条反馈已经关闭"
        default: ""
        }
    }
    static func tint(_ s: String) -> Color {
        switch s {
        case "investigating": .blue
        case "merge_pending": .purple
        case "merged", "released": .green
        case "no_fix": .orange
        case "closed": FCFeedbackApp.textTertiary
        default: FCFeedbackApp.textSecondary
        }
    }
}

@MainActor @Observable
final class FCFeedbackStore {
    static let shared = FCFeedbackStore()
    private static let key = "fc.feedback.mine.v1"
    private(set) var records: [FCFeedbackRecord] = []
    private(set) var refreshing = false
    var unreadCount: Int { records.filter { $0.unread == true }.count }

    init() {
        if let d = UserDefaults.standard.data(forKey: Self.key),
           let r = try? JSONDecoder().decode([FCFeedbackRecord].self, from: d) { records = r }
    }
    private func save() {
        if let d = try? JSONEncoder().encode(records) { UserDefaults.standard.set(d, forKey: Self.key) }
    }
    func add(_ r: FCFeedbackRecord) { records.insert(r, at: 0); save() }
    func markRead(_ id: String) {
        guard let i = records.firstIndex(where: { $0.id == id }), records[i].unread == true else { return }
        records[i].unread = false; save()
    }
    func supplemented(_ id: String) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].status = .working
        records[i].supplements = (records[i].supplements ?? 0) + 1
        save()
    }

    /// 拉一次进度（打开 App / 进「我的反馈」时调；没有进行中的反馈就不发请求）
    func refresh() async {
        let open = records.filter { $0.token != nil && $0.status != .closed }
        guard !open.isEmpty, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let st = try await FCFeedbackAPI.status(open.compactMap { r in r.token.map { (r.id, $0) } })
            var changed = false
            for s in st {
                guard let i = records.firstIndex(where: { $0.id == s.id }),
                      let status = FCFeedbackRecord.Status(rawValue: s.status) else { continue }
                let reply = s.reply.isEmpty ? nil : s.reply
                let stage = (s.stage ?? "").isEmpty ? nil : s.stage
                if records[i].stage != stage || records[i].ticket != s.ticket {
                    records[i].stage = stage
                    records[i].stageAt = s.stage_at
                    records[i].stages = s.stages
                    records[i].ticket = (s.ticket ?? "").isEmpty ? nil : s.ticket
                    if stage != nil { records[i].unread = true }
                    changed = true
                }
                if records[i].status != status || records[i].reply != reply {
                    records[i].status = status
                    records[i].reply = reply
                    records[i].fixedIn = s.version.isEmpty ? nil : s.version
                    records[i].updatedAt = s.updated_at
                    records[i].unread = true
                    changed = true
                }
            }
            if changed { save() }
        } catch {
            FCFeedbackApp.log("ui 反馈 拉进度失败 \(error.localizedDescription)")
        }
    }
}

// MARK: - 接口

enum FCFeedbackAPI {
    static let base = URL(string: "https://oneduo.app")!
    struct Failure: LocalizedError { let errorDescription: String? }
    struct Submitted: Decodable { let ok: Bool; let id: String?; let token: String?; let error: String? }
    struct StatusItem: Decodable {
        let id: String; let status: String; let reply: String; let version: String; let updated_at: String?
        let stage: String?; let stage_at: String?; let stages: [FCFeedbackStageEvent]?; let ticket: String?
    }

    struct Form {
        private let boundary = "fc-" + UUID().uuidString
        private(set) var body = Data()
        var contentType: String { "multipart/form-data; boundary=\(boundary)" }
        mutating func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        mutating func file(_ name: String, _ filename: String, _ type: String, _ data: Data) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(type)\r\n\r\n".utf8))
            body.append(data)
            body.append(Data("\r\n".utf8))
        }
        func finished() -> Data { body + Data("--\(boundary)--\r\n".utf8) }
    }

    static func post(_ path: String, _ form: Form, progress: @escaping @Sendable (Double) -> Void) async throws -> Submitted {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 300
        let delegate = FCUploadProgress(progress)
        let (data, resp) = try await URLSession.shared.upload(for: req, from: form.finished(), delegate: delegate)
        let r = try? JSONDecoder().decode(Submitted.self, from: data)
        guard let r, r.ok, (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure(errorDescription: r?.error ?? "提交失败（HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)），稍后再试")
        }
        return r
    }

    static func status(_ pairs: [(String, String)]) async throws -> [StatusItem] {
        var c = URLComponents(url: base.appendingPathComponent("api/feedback-status"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "q", value: pairs.prefix(30).map { "\($0.0):\($0.1)" }.joined(separator: ","))]
        let (data, _) = try await URLSession.shared.data(from: c.url!)
        struct R: Decodable { let items: [StatusItem] }
        return try JSONDecoder().decode(R.self, from: data).items
    }

    /// 日志尾部（最多 1MB，从整行开始），按 App 规则脱敏
    @MainActor static func logTail() -> Data? {
        guard let d = try? Data(contentsOf: FCFeedbackApp.logURL), !d.isEmpty else { return nil }
        var tail = d.suffix(1024 * 1024)
        if tail.count < d.count, let nl = tail.firstIndex(of: 0x0A) { tail = tail[(nl + 1)...] }
        return FCFeedbackApp.scrubLog(Data(tail))
    }
}

private final class FCUploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let report: @Sendable (Double) -> Void
    init(_ r: @escaping @Sendable (Double) -> Void) { report = r }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        report(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
}

// MARK: - 附件

struct FCPickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { r in
            let ext = r.file.pathExtension.isEmpty ? "mov" : r.file.pathExtension
            let dst = FileManager.default.temporaryDirectory.appendingPathComponent("fb-src-\(UUID().uuidString.prefix(8)).\(ext)")
            try FileManager.default.copyItem(at: r.file, to: dst)
            return Self(url: dst)
        }
    }
}

@MainActor @Observable
final class FCFeedbackDraft {
    struct Shot: Identifiable { let id = UUID(); let image: UIImage; let data: Data; let type: String }
    struct Video: Identifiable {
        var id = UUID()
        var url: URL?
        var thumb: UIImage?
        var duration: Double = 0
        var originalBytes = 0
        var bytes = 0
        var progress: Double?     // 压缩中 0…1
        var compressed = false
        var error: String?
        var loading: Bool { url == nil }
    }

    static let maxShots = 3
    static let maxVideo = 40 * 1024 * 1024
    var shots: [Shot] = []
    var video: Video?
    var notice: String?
    var busy: Bool { video?.loading == true || video?.progress != nil }
    var slotsLeft: Int { Self.maxShots - shots.count + (video == nil ? 1 : 0) }
    var videoTooBig: Bool { (video?.bytes ?? 0) > Self.maxVideo && !busy }

    func ingest(_ items: [PhotosPickerItem]) async {
        notice = nil
        for item in items {
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                if video != nil { notice = "只能附 1 段视频，多选的没加上"; continue }
                await addVideo(item)
            } else {
                if shots.count >= Self.maxShots { notice = "最多 \(Self.maxShots) 张截图，多选的没加上"; continue }
                if let d = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: d) {
                    shots.append(Self.shot(img, raw: d))
                }
            }
        }
    }

    /// 截图：PNG/JPEG 原样（≤4MB），其他格式（HEIC 等）或太大的转 JPEG
    static func shot(_ img: UIImage, raw: Data) -> Shot {
        let isPNG = raw.starts(with: [0x89, 0x50, 0x4E, 0x47]), isJPEG = raw.starts(with: [0xFF, 0xD8])
        if (isPNG || isJPEG) && raw.count <= 4 * 1024 * 1024 { return Shot(image: img, data: raw, type: isPNG ? "image/png" : "image/jpeg") }
        var q: CGFloat = 0.85
        var d = img.jpegData(compressionQuality: q) ?? Data()
        while d.count > 4 * 1024 * 1024 && q > 0.3 { q -= 0.15; d = img.jpegData(compressionQuality: q) ?? d }
        return Shot(image: img, data: d, type: "image/jpeg")
    }

    func addVideo(file: URL) async {
        video = Video()
        await prepare(file)
    }

    private func addVideo(_ item: PhotosPickerItem) async {
        video = Video()
        guard let m = try? await item.loadTransferable(type: FCPickedMovie.self) else {
            video = nil; notice = "视频读取失败，换一段试试"; return
        }
        await prepare(m.url)
    }

    private func prepare(_ url: URL) async {
        guard let id = video?.id else { return }
        let asset = AVURLAsset(url: url)
        let bytes = Self.size(url)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 300, height: 300)
        let thumb = (try? await gen.image(at: CMTime(seconds: min(0.5, duration / 2), preferredTimescale: 600)).image).map { UIImage(cgImage: $0) }
        guard video?.id == id else { return }
        video = Video(id: id, url: url, thumb: thumb, duration: duration, originalBytes: bytes, bytes: bytes,
                      progress: bytes > FCVideoCompressor.threshold ? 0 : nil)
        FCFeedbackApp.log("ui 反馈 选了视频 \(bytes / 1024)KB \(Int(duration))s")
        guard bytes > FCVideoCompressor.threshold else { return }
        do {
            let out = try await FCVideoCompressor.compress(url) { p in
                Task { @MainActor [weak self] in if self?.video?.id == id, self?.video?.progress != nil { self?.video?.progress = p } }
            }
            guard video?.id == id else { try? FileManager.default.removeItem(at: out); return }
            let nb = Self.size(out)
            if nb < bytes {
                video?.url = out; video?.bytes = nb; video?.compressed = true
            } else {
                try? FileManager.default.removeItem(at: out)
            }
            video?.progress = nil
            FCFeedbackApp.log("ui 反馈 视频压缩 \(bytes / 1024)KB → \(nb / 1024)KB")
        } catch {
            guard video?.id == id else { return }
            video?.progress = nil
            video?.error = "压缩没成功，会按原视频发送"
            FCFeedbackApp.log("ui 反馈 视频压缩失败 \(error.localizedDescription)")
        }
    }

    func removeVideo() { video = nil; notice = nil }
    func removeShot(_ s: Shot) { shots.removeAll { $0.id == s.id }; notice = nil }

    /// 把截图和视频放进表单
    func attach(to form: inout FCFeedbackAPI.Form) throws {
        for (i, s) in shots.enumerated() {
            form.file("images", "shot\(i).\(s.type == "image/png" ? "png" : "jpg")", s.type, s.data)
        }
        if let v = video, let url = v.url {
            let data = try Data(contentsOf: url)
            let mov = url.pathExtension.lowercased() == "mov"
            form.file("video", "video.\(mov ? "mov" : "mp4")", mov ? "video/quicktime" : "video/mp4", data)
        }
    }

    nonisolated static func size(_ url: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.intValue ?? 0 }
}

func fcBytes(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }
private func fcDuration(_ s: Double) -> String { let t = Int(s.rounded()); return String(format: "%d:%02d", t / 60, t % 60) }
private let fcZH = Locale(identifier: "zh_CN")

// MARK: - 附件区（反馈页 / 补充页共用）

struct FCAttachmentSection: View {
    @Bindable var draft: FCFeedbackDraft
    @State private var picks: [PhotosPickerItem] = []
    private let tile: CGFloat = 76

    var body: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: tile, maximum: tile), spacing: 10, alignment: .leading)], alignment: .leading, spacing: 10) {
                ForEach(draft.shots) { s in
                    Color.clear
                        .overlay { Image(uiImage: s.image).resizable().scaledToFill() }
                        .frame(width: tile, height: tile)
                        .clipShape(RoundedRectangle(cornerRadius: FCFeedbackApp.radius, style: .continuous))
                        .overlay(alignment: .topTrailing) { removeButton { draft.removeShot(s) } }
                }
                if let v = draft.video { videoTile(v) }
                if draft.slotsLeft > 0 {
                    PhotosPicker(selection: $picks, maxSelectionCount: draft.slotsLeft,
                                 matching: draft.video == nil ? .any(of: [.images, .videos]) : .images,
                                 photoLibrary: .shared()) {
                        VStack(spacing: 4) {
                            Image(systemName: "plus").font(.title3.weight(.semibold))
                            Text("添加").font(.caption2)
                        }
                        .foregroundStyle(FCFeedbackApp.textSecondary)
                        .frame(width: tile, height: tile)
                        .background(FCFeedbackApp.surfaceHigh, in: RoundedRectangle(cornerRadius: FCFeedbackApp.radius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("fc.feedback.add")
                }
            }
            .padding(.vertical, 4)
            if let v = draft.video, !v.loading { videoStatus(v) }
            if let n = draft.notice { Text(n).font(.footnote).foregroundStyle(.orange) }
        } header: { Text("截图 / 视频") } footer: {
            Text("最多 \(FCFeedbackDraft.maxShots) 张截图和 1 段视频（录屏、手机拍的都行）。超过 10MB 的视频会自动压缩。")
        }
        .listRowBackground(FCFeedbackApp.surface)
        .onChange(of: picks) { _, items in
            guard !items.isEmpty else { return }
            picks = []
            Task { await draft.ingest(items) }
        }
    }

    private func videoTile(_ v: FCFeedbackDraft.Video) -> some View {
        ZStack {
            // 缩略图按格子裁：scaledToFill 直接放进 ZStack 会把 ZStack 撑大，底部的时长条就被裁出格子
            FCFeedbackApp.surfaceHigh
                .overlay { if let t = v.thumb { Image(uiImage: t).resizable().scaledToFill() } }
                .clipped()
            if v.loading {
                ProgressView()
            } else if let p = v.progress {
                Color.black.opacity(0.45)
                VStack(spacing: 4) {
                    ProgressView(value: p).progressViewStyle(.circular).tint(.white)
                    Text("\(Int(p * 100))%").font(.caption2.monospacedDigit().weight(.semibold)).foregroundStyle(.white)
                }
            } else {
                VStack {
                    Spacer()
                    HStack(spacing: 3) {
                        Image(systemName: "video.fill").font(.system(size: 9))
                        Text(fcDuration(v.duration)).font(.caption2.monospacedDigit())
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
                }
            }
        }
        .frame(width: tile, height: tile)
        .clipShape(RoundedRectangle(cornerRadius: FCFeedbackApp.radius, style: .continuous))
        .overlay(alignment: .topTrailing) { removeButton { draft.removeVideo() } }
        .accessibilityIdentifier("fc.feedback.video")
    }

    @ViewBuilder
    private func videoStatus(_ v: FCFeedbackDraft.Video) -> some View {
        let bad = v.error != nil || draft.videoTooBig
        HStack(spacing: 6) {
            Image(systemName: v.progress != nil ? "arrow.down.right.and.arrow.up.left" : (bad ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                .foregroundStyle(bad ? .orange : (v.progress != nil ? FCFeedbackApp.textSecondary : .green))
            Group {
                if v.progress != nil {
                    Text("视频 \(fcBytes(v.originalBytes))，正在压缩…")
                } else if draft.videoTooBig {
                    Text("视频压完还有 \(fcBytes(v.bytes))，超过 40MB 传不上去，剪短一点再选")
                } else if let e = v.error {
                    Text(e)
                } else if v.compressed {
                    Text("视频已压缩：\(fcBytes(v.originalBytes)) → \(fcBytes(v.bytes))")
                } else {
                    Text("视频 \(fcBytes(v.bytes))，不用压缩")
                }
            }
            .foregroundStyle(FCFeedbackApp.textSecondary)
            Spacer()
        }
        .font(.footnote)
        .accessibilityIdentifier("fc.feedback.videoStatus")
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .black.opacity(0.6))
                .font(.system(size: 20))
        }
        .buttonStyle(.plain)
        .padding(3)
    }
}

/// 底部固定的提交按钮（带上传进度）
struct FCSubmitBar: View {
    let title: String
    let enabled: Bool
    let sending: Bool
    let progress: Double?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if sending {
                    HStack(spacing: 8) {
                        ProgressView().tint(FCFeedbackApp.textPrimary)
                        if let p = progress, p > 0.02 { Text("上传中 \(Int(p * 100))%").font(.headline.monospacedDigit()) }
                    }
                } else {
                    Text(title).font(.headline)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 50)
            .background(enabled || sending ? FCFeedbackApp.accent : FCFeedbackApp.surfaceHigh,
                        in: RoundedRectangle(cornerRadius: FCFeedbackApp.radius + 2, style: .continuous))
            .foregroundStyle(enabled || sending ? FCFeedbackApp.onAccent : FCFeedbackApp.textTertiary)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier("fc.feedback.submit")
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 8)
        .background(FCFeedbackApp.background)
    }
}

// MARK: - 反馈页

struct FCFeedbackScreen: View {
    enum Kind: String, CaseIterable { case bug = "Bug", suggestion = "建议", other = "其他"
        var api: String { switch self { case .bug: "bug"; case .suggestion: "建议"; case .other: "其他" } }
    }

    @State private var kind: Kind = .bug
    @State private var text = ""
    @State private var device = FCDeviceInfo.model
    @State private var system = FCDeviceInfo.system
    @State private var draft = FCFeedbackDraft()
    @State private var attachLog = true
    @State private var logBytes: Int?
    @State private var sending = false
    @State private var upload: Double?
    @State private var error: String?
    @State private var done: FCFeedbackRecord?
    @State private var openedAt = Date()
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { trimmed.count >= 4 && !draft.busy && !draft.videoTooBig && !sending }

    var body: some View {
        Group {
            if let done { FCFeedbackDone(record: done) { dismiss() } } else { form }
        }
        .background(FCFeedbackApp.background)
        .navigationTitle("问题反馈")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            openedAt = Date()
            logBytes = FCFeedbackApp.logSize
            FCFeedbackApp.log("ui 打开反馈页")
            #if DEBUG
            // 测试：直接带一段本机视频进来（模拟器里点不了系统相册）
            if let p = ProcessInfo.processInfo.environment["FC_FEEDBACK_VIDEO"], draft.video == nil {
                await draft.addVideo(file: URL(fileURLWithPath: p))
            }
            if let p = ProcessInfo.processInfo.environment["FC_FEEDBACK_IMAGE"], draft.shots.isEmpty,
               let d = try? Data(contentsOf: URL(fileURLWithPath: p)), let img = UIImage(data: d) {
                draft.shots.append(FCFeedbackDraft.shot(img, raw: d))
            }
            if let t = ProcessInfo.processInfo.environment["FC_FEEDBACK_TEXT"], text.isEmpty { text = t }
            #endif
        }
        .alert("没提交成功", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private var form: some View {
        List {
            Section {
                Picker("类型", selection: $kind) {
                    ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowSeparator(.hidden)
                FCTextBox(text: $text, focused: $focused,
                          placeholder: kind == .bug ? "在哪个页面、做了什么、出现了什么问题？" : "说说你的想法")
            } header: { Text("遇到了什么问题") } footer: {
                HStack {
                    if !trimmed.isEmpty && trimmed.count < 4 { Text("再多写几个字").foregroundStyle(FCFeedbackApp.accent) }
                    Spacer()
                    Text("\(text.count)/2000").monospacedDigit()
                }
            }
            .listRowBackground(FCFeedbackApp.surface)

            FCAttachmentSection(draft: draft)

            Section {
                field("机型", "例如 iPhone 16 Pro", $device, id: "fc.feedback.device")
                field("系统", "例如 iOS 26.1", $system, id: "fc.feedback.system")
                HStack {
                    Text("版本").foregroundStyle(FCFeedbackApp.textSecondary).frame(width: 44, alignment: .leading)
                    Text(FCDeviceInfo.appVersion).foregroundStyle(FCFeedbackApp.textPrimary)
                    Spacer()
                }
            } header: { Text("设备") } footer: {
                Text("已自动填好，不对可以直接改。")
            }
            .listRowBackground(FCFeedbackApp.surface)

            Section {
                FCLogRow(on: $attachLog, bytes: logBytes)
            } footer: {
                Text("记录 App 里的操作和播放出错情况，帮开发者更快找到问题。不含账号密码，昵称会替换成代号。")
            }
            .listRowBackground(FCFeedbackApp.surface)
        }
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .disabled(sending)
        // 提交固定在底部：表单往下滚时导航栏会收起，放右上角会找不到
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !focused {
                FCSubmitBar(title: draft.busy ? "视频压缩中…" : (trimmed.count < 4 ? "先写一下遇到的问题" : "提交"),
                            enabled: canSend, sending: sending, progress: upload) { Task { await submit() } }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focused = false }
            }
        }
    }

    private func field(_ label: String, _ prompt: String, _ value: Binding<String>, id: String) -> some View {
        HStack {
            Text(label).foregroundStyle(FCFeedbackApp.textSecondary).frame(width: 44, alignment: .leading)
            TextField(prompt, text: value)
                .foregroundStyle(FCFeedbackApp.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier(id)
        }
    }

    private func submit() async {
        focused = false
        sending = true; upload = nil
        defer { sending = false }
        let dev = device.trimmingCharacters(in: .whitespaces), sys = system.trimmingCharacters(in: .whitespaces)
        var form = FCFeedbackAPI.Form()
        form.field("source", "app")
        form.field("project", FCFeedbackApp.project)
        form.field("kind", kind.api)
        form.field("text", trimmed)
        form.field("device", dev)
        form.field("system", sys)
        form.field("version", FCDeviceInfo.appVersion)
        // 服务端拿它防机器人（打开页面 3 秒内提交的丢弃）
        form.field("t", String(Int(openedAt.timeIntervalSince1970 * 1000)))
        FCFeedbackApp.log("ui 反馈 提交 图\(draft.shots.count) 视频\(draft.video?.bytes ?? 0) 日志\(attachLog ? 1 : 0)")
        let logData = attachLog ? FCFeedbackAPI.logTail() : nil
        do {
            try draft.attach(to: &form)
            if let logData { form.file("log", "log.txt", "text/plain", logData) }
            let r = try await FCFeedbackAPI.post("api/feedback", form) { p in Task { @MainActor in upload = p } }
            guard let id = r.id else { throw FCFeedbackAPI.Failure(errorDescription: "提交失败，稍后再试") }
            let rec = FCFeedbackRecord(id: id, token: r.token, date: Date(), kind: kind.rawValue, text: trimmed,
                                       device: dev, system: sys, version: FCDeviceInfo.appVersion, images: draft.shots.count,
                                       videoBytes: draft.video?.bytes, logAttached: logData != nil, status: .received)
            FCFeedbackStore.shared.add(rec)
            FCFeedbackApp.log("ui 反馈 已提交 \(id)")
            withAnimation(.snappy) { done = rec }
        } catch {
            FCFeedbackApp.log("ui 反馈 提交失败 \(error.localizedDescription)")
            self.error = (error as? URLError).map { _ in "网络连不上，检查一下网络再试" } ?? error.localizedDescription
        }
    }
}

/// 多行输入框（带占位文字，最多 2000 字）
struct FCTextBox: View {
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let placeholder: String
    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(FCFeedbackApp.textTertiary)
                    .padding(.top, 8).padding(.leading, 5)
                    .allowsHitTesting(false)
            }
            TextEditor(text: $text)
                .focused(focused)
                .frame(minHeight: 130)
                .scrollContentBackground(.hidden)
                .foregroundStyle(FCFeedbackApp.textPrimary)
                .accessibilityIdentifier("fc.feedback.text")
                .onChange(of: text) { _, v in if v.count > 2000 { text = String(v.prefix(2000)) } }
        }
    }
}

/// 「附带操作日志」开关行
struct FCLogRow: View {
    @Binding var on: Bool
    let bytes: Int?
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 29, height: 29)
                .background(Color.indigo.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("附带操作日志").font(.body).foregroundStyle(FCFeedbackApp.textPrimary)
                Text(bytes.map { "最近的操作记录，约 \(fcBytes(min($0, 1_048_576)))" } ?? "暂时还没有日志")
                    .font(.caption).foregroundStyle(FCFeedbackApp.textTertiary)
            }
            Spacer(minLength: 8)
            Toggle("附带操作日志", isOn: $on).labelsHidden().tint(Color(uiColor: .systemGreen))
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("fc.feedback.log")
    }
}

// MARK: - 提交成功

private struct FCFeedbackDone: View {
    let record: FCFeedbackRecord
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
            Text("已提交").font(.title2.weight(.semibold)).foregroundStyle(FCFeedbackApp.textPrimary)
            Text("编号 \(record.id)").font(.subheadline.monospaced()).foregroundStyle(FCFeedbackApp.textSecondary)
                .accessibilityIdentifier("fc.feedback.doneID")
            Text("开发者处理后，进度会显示在「我的反馈」里。")
                .font(.subheadline).foregroundStyle(FCFeedbackApp.textSecondary)
            Spacer()
            NavigationLink { FCMyFeedbackScreen() } label: {
                Text("查看我的反馈").font(.headline).frame(maxWidth: .infinity).frame(height: 48)
                    .background(FCFeedbackApp.accent, in: RoundedRectangle(cornerRadius: FCFeedbackApp.radius + 2, style: .continuous))
                    .foregroundStyle(FCFeedbackApp.onAccent)
            }
            .accessibilityIdentifier("fc.feedback.openMine")
            Button("完成", action: onClose).foregroundStyle(FCFeedbackApp.textSecondary).frame(height: 40)
        }
        .padding(.horizontal, 24).padding(.bottom, 12)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 我的反馈

struct FCMyFeedbackScreen: View {
    @State private var store = FCFeedbackStore.shared

    var body: some View {
        List {
            if store.records.isEmpty {
                Section {
                    VStack(spacing: 8) {
                        Image(systemName: "tray").font(.title).foregroundStyle(FCFeedbackApp.textTertiary)
                        Text("还没有反馈过问题").foregroundStyle(FCFeedbackApp.textSecondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 30)
                }
                .listRowBackground(FCFeedbackApp.surface)
            } else {
                Section {
                    ForEach(store.records) { r in
                        NavigationLink { FCFeedbackDetail(id: r.id) } label: { row(r) }
                            .accessibilityIdentifier("fc.feedback.row.\(r.id)")
                    }
                } footer: { Text("开发者处理后，这里的状态会更新。") }
                .listRowBackground(FCFeedbackApp.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .background(FCFeedbackApp.background)
        .navigationTitle("我的反馈")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
        // 页面开着时每 15 秒拉一次（回到前台 .task 会重新开始）
        .task {
            while !Task.isCancelled {
                await store.refresh()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func row(_ r: FCFeedbackRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let st = r.stage { FCFeedbackStagePill(stage: st) } else { FCFeedbackStatusPill(status: r.status) }
                if r.unread == true { Circle().fill(FCFeedbackApp.accent).frame(width: 8, height: 8) }
                Spacer()
                Text(r.date.formatted(.dateTime.month().day().hour().minute().locale(fcZH))).font(.caption).foregroundStyle(FCFeedbackApp.textTertiary)
            }
            Text(r.text).lineLimit(2).foregroundStyle(FCFeedbackApp.textPrimary)
            if let reply = r.reply {
                Text(reply).font(.footnote).lineLimit(2).foregroundStyle(FCFeedbackApp.textSecondary)
            }
        }
        .padding(.vertical, 4)
    }
}

struct FCFeedbackStagePill: View {
    let stage: String
    var body: some View {
        let t = FCFeedbackStage.tint(stage)
        Text(FCFeedbackStage.label(stage)).font(.caption.weight(.semibold))
            .padding(.horizontal, 8).frame(height: 22)
            .foregroundStyle(t)
            .background(t.opacity(0.16), in: Capsule())
    }
}

struct FCFeedbackStageTrack: View {
    let record: FCFeedbackRecord
    var body: some View {
        let stage = record.stage ?? "review"
        let idx = FCFeedbackStage.main.firstIndex(of: stage)
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .top) {
                GeometryReader { g in
                    let n = CGFloat(FCFeedbackStage.main.count), col = g.size.width / n
                    let full = g.size.width - col
                    let lit = CGFloat(idx ?? 0) * col
                    ZStack(alignment: .leading) {
                        Capsule().fill(FCFeedbackApp.textTertiary.opacity(0.3)).frame(width: full, height: 2)
                        Capsule().fill(FCFeedbackStage.tint(stage)).frame(width: idx == nil ? 0 : lit, height: 2)
                    }
                    .offset(x: col / 2, y: 9)
                }
                .frame(height: 20)
                HStack(spacing: 0) {
                    ForEach(Array(FCFeedbackStage.main.enumerated()), id: \.offset) { i, s in
                        let done = idx.map { i <= $0 } ?? false
                        let cur = i == idx
                        let tint = done ? FCFeedbackStage.tint(stage) : FCFeedbackApp.textTertiary
                        VStack(spacing: 6) {
                            ZStack {
                                if cur { Circle().fill(tint.opacity(0.25)).frame(width: 20, height: 20) }
                                Circle().fill(done ? tint : FCFeedbackApp.surface).frame(width: cur ? 12 : 10, height: cur ? 12 : 10)
                                    .overlay(Circle().stroke(tint, lineWidth: done ? 0 : 1.5))
                            }
                            .frame(height: 20)
                            Text(FCFeedbackStage.label(s)).font(.caption2.weight(cur ? .semibold : .regular))
                                .foregroundStyle(done ? FCFeedbackApp.textPrimary : FCFeedbackApp.textTertiary)
                                .lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            HStack(spacing: 6) {
                FCFeedbackStagePill(stage: stage)
                Text(FCFeedbackStage.hint(stage)).font(.footnote).foregroundStyle(FCFeedbackApp.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let t = record.ticket {
                Text("工单 \(t)" + (fcStageTime(record.stageAt).map { " · \($0)更新" } ?? ""))
                    .font(.caption).foregroundStyle(FCFeedbackApp.textTertiary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fc.feedback.stage")
    }
}

func fcStageTime(_ iso: String?) -> String? {
    guard let iso else { return nil }
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    guard let d = f.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return nil }
    return d.formatted(.dateTime.month().day().hour().minute().locale(fcZH))
}

struct FCFeedbackStatusPill: View {
    let status: FCFeedbackRecord.Status
    var body: some View {
        Text(status.label).font(.caption.weight(.semibold))
            .padding(.horizontal, 8).frame(height: 22)
            .foregroundStyle(status.tint)
            .background(status.tint.opacity(0.16), in: Capsule())
    }
}

private struct FCFeedbackDetail: View {
    let id: String
    @State private var store = FCFeedbackStore.shared
    @State private var supplementing = false
    private var record: FCFeedbackRecord? { store.records.first { $0.id == id } }

    var body: some View {
        List {
            if let record {
                if record.stage != nil {
                    Section {
                        FCFeedbackStageTrack(record: record)
                    } header: { Text("工单进度") }
                    .listRowBackground(FCFeedbackApp.surface)
                }
                Section {
                    HStack {
                        if record.stage == nil || record.status != .received { FCFeedbackStatusPill(status: record.status) }
                        Spacer(); Text(record.id).font(.caption.monospaced()).foregroundStyle(FCFeedbackApp.textTertiary)
                    }
                    if let reply = record.reply {
                        Text(reply).foregroundStyle(FCFeedbackApp.textPrimary).accessibilityIdentifier("fc.feedback.reply")
                    } else {
                        Text("开发者还没有回复").foregroundStyle(FCFeedbackApp.textTertiary)
                    }
                    if let v = record.fixedIn, record.status == .fixed {
                        info("修复版本", v)
                    }
                    if record.status == .cannotReproduce || record.status == .received || record.status == .working, record.token != nil {
                        Button { supplementing = true } label: {
                            Label(record.status == .cannotReproduce ? "补充说明（推荐附一段录屏）" : "补充说明",
                                  systemImage: "plus.bubble")
                        }
                        .foregroundStyle(FCFeedbackApp.accent)
                        .accessibilityIdentifier("fc.feedback.supplement")
                    }
                } header: { Text("开发者回复") } footer: {
                    if (record.supplements ?? 0) > 0 { Text("已补充 \(record.supplements ?? 0) 次") }
                }
                .listRowBackground(FCFeedbackApp.surface)

                Section {
                    Text(record.text).foregroundStyle(FCFeedbackApp.textPrimary).textSelection(.enabled)
                } header: { Text("你提交的问题（\(record.kind)）") }
                .listRowBackground(FCFeedbackApp.surface)

                Section {
                    info("机型", record.device)
                    info("系统", record.system)
                    info("版本", record.version)
                    info("附件", attachments(record))
                    info("操作日志", record.logAttached ? "已附带" : "没有附带")
                    info("提交时间", record.date.formatted(.dateTime.year().month().day().hour().minute().locale(fcZH)))
                }
                .listRowBackground(FCFeedbackApp.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .background(FCFeedbackApp.background)
        .navigationTitle("反馈详情")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { store.markRead(id) }
        .sheet(isPresented: $supplementing) {
            if let record { NavigationStack { FCSupplementScreen(record: record) } }
        }
    }

    private func attachments(_ r: FCFeedbackRecord) -> String {
        var p: [String] = []
        if r.images > 0 { p.append("截图 \(r.images) 张") }
        if let v = r.videoBytes { p.append("视频 \(fcBytes(v))") }
        return p.isEmpty ? "无" : p.joined(separator: "、")
    }

    private func info(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(FCFeedbackApp.textSecondary); Spacer(); Text(v).foregroundStyle(FCFeedbackApp.textPrimary).multilineTextAlignment(.trailing) }
    }
}

// MARK: - 补充说明

private struct FCSupplementScreen: View {
    let record: FCFeedbackRecord
    @State private var text = ""
    @State private var draft = FCFeedbackDraft()
    @State private var attachLog = true
    @State private var sending = false
    @State private var upload: Double?
    @State private var error: String?
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { (trimmed.count >= 2 || !draft.shots.isEmpty || draft.video != nil) && !draft.busy && !draft.videoTooBig && !sending }

    var body: some View {
        List {
            Section {
                FCTextBox(text: $text, focused: $focused, placeholder: "具体是怎么操作的？第几步出的问题？")
            } header: { Text("补充说明") } footer: {
                if record.status == .cannotReproduce { Text("开发者那边没复现出来。写清楚操作步骤、附一段录屏，最容易找到问题。") }
            }
            .listRowBackground(FCFeedbackApp.surface)
            FCAttachmentSection(draft: draft)
            Section { FCLogRow(on: $attachLog, bytes: FCFeedbackApp.logSize) }
                .listRowBackground(FCFeedbackApp.surface)
        }
        .scrollContentBackground(.hidden)
        .background(FCFeedbackApp.background)
        .navigationTitle("补充说明")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(sending)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !focused {
                FCSubmitBar(title: draft.busy ? "视频压缩中…" : "提交补充", enabled: canSend, sending: sending, progress: upload) {
                    Task { await submit() }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("完成") { focused = false } }
        }
        .alert("没提交成功", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func submit() async {
        guard let token = record.token else { return }
        focused = false
        sending = true; upload = nil
        defer { sending = false }
        var form = FCFeedbackAPI.Form()
        form.field("id", record.id)
        form.field("token", token)
        form.field("text", trimmed)
        form.field("device", FCDeviceInfo.model)
        form.field("system", FCDeviceInfo.system)
        form.field("version", FCDeviceInfo.appVersion)
        do {
            try draft.attach(to: &form)
            if attachLog, let d = FCFeedbackAPI.logTail() { form.file("log", "log.txt", "text/plain", d) }
            _ = try await FCFeedbackAPI.post("api/feedback-more", form) { p in Task { @MainActor in upload = p } }
            FCFeedbackStore.shared.supplemented(record.id)
            FCFeedbackApp.log("ui 反馈 补充 \(record.id)")
            dismiss()
        } catch {
            self.error = (error as? URLError).map { _ in "网络连不上，检查一下网络再试" } ?? error.localizedDescription
        }
    }
}
