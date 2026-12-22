import SwiftUI
import UIKit

// 关于页「关注我们」「我们的其他 App」等分组的内容从官网拉：https://oneduo.app/about/about.json
// 后台改 about.json（加 App、去掉抖音、加新分组），App 下次打开关于页就显示新的，不用发版。
// 拉不到时：先用上次存下的一份，再没有就用 ODAboutContent.builtin（和官网初始内容一样）。
// 抖多 / 果多两个 App 用同一份文件，改了两边一起改。

/// 官网上的关于页内容。字段基本都是可选的：网上多了不认识的字段不影响，少了就不显示那一块。
struct ODAboutContent: Codable, Equatable {
    var schema: Int?
    var sections: [Section]

    struct Section: Codable, Equatable, Identifiable {
        var id: String
        var title: String?
        var footer: String?
        var only: [String]?
        var hide: [String]?
        var items: [Item]
    }

    struct Item: Codable, Equatable, Identifiable {
        var id: String
        var kind: String          // douyin / app / link，不认识的种类不显示
        var title: String
        var subtitle: String?
        var icon: String?
        var url: String?
        var only: [String]?
        var hide: [String]?
        var douyin_id: String?    // 抖音卡：抖音号（长按复制）
        var uid: String?          // 抖音卡：拉起抖音 App 用
        var sec_uid: String?      // 抖音卡：网页版 / 抖多里打开作者页用
        var button: String?       // 抖音卡右边的按钮字，比如「去关注」
    }

    static let base = URL(string: "https://oneduo.app/about/")!
    static let url = URL(string: "https://oneduo.app/about/about.json")!

    /// 当前 App 该显示的分组：去掉自己那一行、按 only / hide 过滤、去掉不认识或缺字段的行和空分组。
    func sections(for app: String) -> [Section] {
        func shows(_ only: [String]?, _ hide: [String]?) -> Bool {
            if let only, !only.isEmpty, !only.contains(app) { return false }
            if let hide, hide.contains(app) { return false }
            return true
        }
        return sections.compactMap { s in
            guard shows(s.only, s.hide) else { return nil }
            var s = s
            s.items = s.items.filter { $0.id != app && shows($0.only, $0.hide) && $0.isUsable }
            return s.items.isEmpty ? nil : s
        }
    }

    static func iconURL(_ name: String?) -> URL? {
        guard let name, !name.isEmpty else { return nil }
        if name.hasPrefix("https://") { return URL(string: name) }
        return URL(string: name, relativeTo: base)?.absoluteURL
    }

    /// 内置的一份（没网又没缓存时用），和官网初始版一致。
    static let builtin = ODAboutContent(schema: 1, sections: [
        Section(id: "family", title: "我们的其他 App", footer: nil, only: nil, hide: nil, items: [
            Item(id: "yinduo", kind: "app", title: "音多 YinDuo", subtitle: "音乐本无门户，多平台聚合（iPhone）", icon: "yinduo.png", url: "https://github.com/81199000/YinDuo"),
            Item(id: "douduo", kind: "app", title: "抖多 DouDuo", subtitle: "第三方抖音客户端", icon: "douduo.png", url: "https://github.com/81199000/DouDuo"),
            Item(id: "guoduo", kind: "app", title: "果多 GuoDuo", subtitle: "红果短剧客户端", icon: "guoduo.png", url: "https://github.com/81199000/GuoDuo"),
            Item(id: "guoduo-tv", kind: "app", title: "果多 TV", subtitle: "安卓电视版", icon: "guoduo.png", url: "https://github.com/81199000/GuoDuo-TV"),
            Item(id: "oneduo", kind: "app", title: "一键签 OneDuo", subtitle: "电脑一键签名装机", icon: "oneduo.png", url: "https://github.com/81199000/OneDuo"),
            Item(id: "download", kind: "link", title: "全部下载", subtitle: "oneduo.app", icon: "oneduo.png", url: "https://oneduo.app"),
        ]),
    ])
}

extension ODAboutContent.Item {
    init(id: String, kind: String, title: String, subtitle: String? = nil, icon: String? = nil, url: String? = nil,
         douyin_id: String? = nil, uid: String? = nil, sec_uid: String? = nil, button: String? = nil) {
        self.init(id: id, kind: kind, title: title, subtitle: subtitle, icon: icon, url: url, only: nil, hide: nil,
                  douyin_id: douyin_id, uid: uid, sec_uid: sec_uid, button: button)
    }

    /// 能显示的行：抖音卡要有 uid 或 sec_uid；App / 链接要有 https 地址。
    var isUsable: Bool {
        switch kind {
        case "douyin": return !(uid ?? "").isEmpty || !(sec_uid ?? "").isEmpty
        case "app", "link": return linkURL?.scheme == "https"
        default: return false
        }
    }
    var linkURL: URL? { url.flatMap(URL.init(string:)) }
}

/// 拉取 + 缓存。打开关于页先显示缓存（或内置），后台拉到新的就换上；最多 1 小时拉一次。
@MainActor
final class ODAboutStore: ObservableObject {
    static let shared = ODAboutStore()
    @Published private(set) var content: ODAboutContent

    private static let cacheKey = "od_about_content_v1"
    private static let fetchedKey = "od_about_fetched_at"
    private var loading = false

    private init() {
        if ProcessInfo.processInfo.environment["OD_ABOUT_BUILTIN"] == "1" { content = .builtin; return }
        if let d = UserDefaults.standard.data(forKey: Self.cacheKey),
           let c = try? JSONDecoder().decode(ODAboutContent.self, from: d), !c.sections.isEmpty {
            content = c
        } else {
            content = .builtin
        }
    }

    func refresh(force: Bool = false) async {
        if ProcessInfo.processInfo.environment["OD_ABOUT_BUILTIN"] == "1" { return }
        var source = ODAboutContent.url
        var force = force
        #if DEBUG
        // 调试：OD_ABOUT_URL 指到本机文件服务，模拟「后台改了内容」；每次都拉
        if let s = ProcessInfo.processInfo.environment["OD_ABOUT_URL"], let u = URL(string: s) { source = u; force = true }
        #endif
        let last = UserDefaults.standard.double(forKey: Self.fetchedKey)
        guard !loading, force || Date().timeIntervalSince1970 - last > 3600 else { return }
        loading = true
        defer { loading = false }
        var req = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let c = try? JSONDecoder().decode(ODAboutContent.self, from: data) else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.fetchedKey)
        // 网上那份是空的（比如写错删光了）就不覆盖，保留原来能用的
        guard !c.sections.isEmpty else { return }
        UserDefaults.standard.set(data, forKey: Self.cacheKey)
        if c != content { content = c }
    }
}

/// 抖音主页跳转：抖多里接自己的作者页；其他 App 拉起抖音 App，没装就开网页版。
enum ODDouyinAccount {
    /// App 自己能打开抖音主页时接这里（抖多 = 在抖多里打开作者页），参数是 sec_uid。
    @MainActor static var openInApp: ((String) -> Void)?

    @MainActor static func open(uid: String?, secUID: String?) {
        if let openInApp, let secUID, !secUID.isEmpty { openInApp(secUID); return }
        let web = secUID.flatMap { $0.isEmpty ? nil : URL(string: "https://www.douyin.com/user/\($0)") }
        guard let uid, !uid.isEmpty, let app = URL(string: "snssdk1128://user/profile/\(uid)") else {
            if let web { UIApplication.shared.open(web) }
            return
        }
        UIApplication.shared.open(app, options: [:]) { ok in
            if !ok, let web { UIApplication.shared.open(web) }
        }
    }
}

/// 关于页里从官网来的那几组（每组一个 Section），直接放进 List / Form。
/// app：当前 App 的 id（douduo / guoduo），用来去掉自己、按 only / hide 过滤。
struct ODAboutSections: View {
    let app: String
    var titleColor: Color = .primary
    var subtitleColor: Color = .secondary
    var chevronColor: Color = Color(uiColor: .tertiaryLabel)
    var rowBackground: Color? = nil
    @ObservedObject private var store = ODAboutStore.shared

    var body: some View {
        ForEach(store.content.sections(for: app)) { section in
            Section {
                ForEach(section.items) { item in
                    if item.kind == "douyin" {
                        ODDouyinAccountRow(item: item, titleColor: titleColor, subtitleColor: subtitleColor)
                    } else {
                        ODLinkRow(item: item, titleColor: titleColor, subtitleColor: subtitleColor, chevronColor: chevronColor)
                    }
                }
            } header: {
                if let t = section.title, !t.isEmpty { Text(t) }
            } footer: {
                if let f = section.footer, !f.isEmpty { Text(f) }
            }
            .listRowBackground(rowBackground)
        }
        .task { await store.refresh() }
    }
}

/// 抖音卡：抖音色图标 + 名字 + 抖音号 + 按钮，点整行跳抖音主页；长按复制抖音号 / 打开网页版。
struct ODDouyinAccountRow: View {
    let item: ODAboutContent.Item
    var titleColor: Color = .primary
    var subtitleColor: Color = .secondary
    @State private var copied = false

    var body: some View {
        Button { ODDouyinAccount.open(uid: item.uid, secUID: item.sec_uid) } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.black)
                    Image(systemName: "music.note").font(.system(size: 16, weight: .heavy))
                        .foregroundStyle(Color(red: 0.15, green: 0.95, blue: 0.93)).offset(x: -1, y: -1)
                    Image(systemName: "music.note").font(.system(size: 16, weight: .heavy))
                        .foregroundStyle(Color(red: 1.0, green: 0.17, blue: 0.33)).offset(x: 1, y: 1).blendMode(.screen)
                }
                .frame(width: 29, height: 29)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.body).foregroundStyle(titleColor)
                    if copied {
                        Text("抖音号已复制").font(.footnote).foregroundStyle(subtitleColor).lineLimit(1)
                    } else if let s = item.subtitle, !s.isEmpty {
                        Text(s).font(.footnote).foregroundStyle(subtitleColor).lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if let b = item.button, !b.isEmpty {
                    Text(b).font(.footnote.weight(.bold)).foregroundStyle(.white)
                        .padding(.horizontal, 11).padding(.vertical, 5)
                        .background(Color(red: 1.0, green: 0.17, blue: 0.33), in: Capsule())
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let id = item.douyin_id, !id.isEmpty {
                Button("复制抖音号", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = id
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                }
            }
            if let sec = item.sec_uid, !sec.isEmpty, let web = URL(string: "https://www.douyin.com/user/\(sec)") {
                Button("打开网页版", systemImage: "safari") { UIApplication.shared.open(web) }
            }
        }
        .accessibilityIdentifier("about.douyin")
    }
}

/// 一行 App / 链接：圆角小图标 + 名字 + 一句话，点开链接。
/// 图标：官网的四个文件名先用 App 内置的同一张（没网也有图），其他从官网取。
struct ODLinkRow: View {
    let item: ODAboutContent.Item
    var titleColor: Color = .primary
    var subtitleColor: Color = .secondary
    var chevronColor: Color = Color(uiColor: .tertiaryLabel)
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button { if let u = item.linkURL { openURL(u) } } label: {
            HStack(spacing: 14) {
                icon
                    .frame(width: 29, height: 29)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.body).foregroundStyle(titleColor)
                    if let s = item.subtitle, !s.isEmpty {
                        Text(s).font(.footnote).foregroundStyle(subtitleColor)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(chevronColor)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("about.item.\(item.id)")
    }

    private var bundled: String? {
        switch item.icon {
        case "yinduo.png": "FamilyYinDuo"
        case "douduo.png": "FamilyDouDuo"
        case "guoduo.png": "FamilyGuoDuo"
        case "oneduo.png": "FamilyOneDuo"
        default: nil
        }
    }

    @ViewBuilder private var icon: some View {
        if let b = bundled, UIImage(named: b) != nil {
            Image(b).resizable().scaledToFill()
        } else if let u = ODAboutContent.iconURL(item.icon) {
            AsyncImage(url: u) { img in img.resizable().scaledToFill() } placeholder: { Color.secondary.opacity(0.15) }
        } else {
            Image(systemName: "app.fill").resizable().scaledToFit().padding(5).foregroundStyle(.secondary)
        }
    }
}
