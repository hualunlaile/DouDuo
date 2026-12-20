import SwiftUI
import UIKit

/// 设置 → 导航胶囊颜色：概念系（概念 / TikTok 概念版）右下导航胶囊的玻璃着色。
/// 默认黑色（和以前一样）；另有透明、彩虹、常用色和自定义色。浅色底时图标自动换成深色，保证看得清。
enum DYNavTint: String, CaseIterable, Identifiable {
    case black, clear, rainbow, white, gray, red, orange, yellow, green, mint, blue, indigo, purple, pink, custom
    var id: String { rawValue }

    static let key = "douyin_concept_nav_tint_v1"
    static let customKey = "douyin_concept_nav_custom_v1"
    static let defaultCustom = "#3A7BFF"

    var title: String {
        switch self {
        case .black: "黑色"
        case .clear: "透明"
        case .rainbow: "彩虹"
        case .white: "白色"
        case .gray: "灰色"
        case .red: "红色"
        case .orange: "橙色"
        case .yellow: "黄色"
        case .green: "绿色"
        case .mint: "薄荷"
        case .blue: "蓝色"
        case .indigo: "靛蓝"
        case .purple: "紫色"
        case .pink: "粉色"
        case .custom: "自定义"
        }
    }

    /// 纯色档的颜色（透明 / 彩虹没有单一颜色；自定义由调用方传入）
    func solid(custom: String) -> Color? {
        switch self {
        case .black: Color.black
        case .clear, .rainbow: nil
        case .white: Color(uiColor: .white)
        case .gray: Color(uiColor: .systemGray)
        case .red: Color(uiColor: .systemRed)
        case .orange: Color(uiColor: .systemOrange)
        case .yellow: Color(uiColor: .systemYellow)
        case .green: Color(uiColor: .systemGreen)
        case .mint: Color(uiColor: .systemMint)
        case .blue: Color(uiColor: .systemBlue)
        case .indigo: Color(uiColor: .systemIndigo)
        case .purple: Color(uiColor: .systemPurple)
        case .pink: Color(uiColor: .systemPink)
        case .custom: Self.color(hex: custom) ?? Color(uiColor: .systemBlue)
        }
    }

    /// 玻璃着色浓度：黑色沿用以前的 0.45；彩色稍浓一点才看得出颜色
    var tintOpacity: Double {
        switch self {
        case .black: DYConceptMetrics.navTint
        case .white: 0.7
        default: 0.6
        }
    }

    static let rainbowColors: [Color] = [
        Color(uiColor: .systemRed), Color(uiColor: .systemOrange), Color(uiColor: .systemYellow),
        Color(uiColor: .systemGreen), Color(uiColor: .systemBlue), Color(uiColor: .systemPurple),
    ]

    /// 底色够浅（白 / 黄 / 浅色自定义）时图标用深色
    func prefersDarkGlyph(custom: String) -> Bool {
        switch self {
        case .white, .yellow: return true
        case .custom:
            guard let c = Self.rgb(hex: custom) else { return false }
            return 0.299 * c.r + 0.587 * c.g + 0.114 * c.b > 0.7
        default: return false
        }
    }

    /// 胶囊底色很深：黑画面上要描边才看得出轮廓
    func needsOutline(custom: String) -> Bool {
        switch self {
        case .black: return true
        case .custom:
            guard let c = Self.rgb(hex: custom) else { return false }
            return 0.299 * c.r + 0.587 * c.g + 0.114 * c.b < 0.25
        default: return false
        }
    }

    static func rgb(hex: String) -> (r: Double, g: Double, b: Double)? {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return (Double((v >> 16) & 0xFF) / 255, Double((v >> 8) & 0xFF) / 255, Double(v & 0xFF) / 255)
    }

    static func color(hex: String) -> Color? {
        rgb(hex: hex).map { Color(uiColor: UIColor(red: $0.r, green: $0.g, blue: $0.b, alpha: 1)) }
    }

    static func hex(_ color: Color) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        func c(_ x: CGFloat) -> Int { Int((min(max(x, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", c(r), c(g), c(b))
    }
}

/// 导航胶囊的玻璃底：按设置着色
struct DYNavTintGlass: ViewModifier {
    @AppStorage(DYNavTint.key) private var raw = DYNavTint.black.rawValue
    @AppStorage(DYNavTint.customKey) private var custom = DYNavTint.defaultCustom
    @Environment(\.appTheme) private var theme

    func body(content: Content) -> some View {
        let t = DYNavTint(rawValue: raw) ?? .black
        switch t {
        case .clear:
            // 透明 = 和上面按钮胶囊同一种毛玻璃（不着色）
            content.ddMediaGlassCapsule()
        case .rainbow:
            content
                .background(LinearGradient(colors: DYNavTint.rainbowColors, startPoint: .top, endPoint: .bottom)
                    .opacity(0.55), in: Capsule())
                .glassEffect(.regular, in: .capsule)
        default:
            let outline = t.needsOutline(custom: custom)
            let edge = theme.media.onMedia.color(for: .dark)
            content
                .glassEffect(.regular.tint((t.solid(custom: custom) ?? Color.black).opacity(t.tintOpacity)), in: .capsule)
                // 深色底（黑 / 深色自定义）压在黑画面上看不出轮廓：描一圈细亮边 + 淡外发光把胶囊勾出来
                .overlay { if outline { Capsule().strokeBorder(edge.opacity(0.22), lineWidth: 0.75) } }
                .shadow(color: edge.opacity(outline ? 0.12 : 0), radius: 6)
        }
    }
}

/// 设置 → 导航胶囊颜色
struct DYNavTintScreen: View {
    @AppStorage(DYNavTint.key) private var raw = DYNavTint.black.rawValue
    @AppStorage(DYNavTint.customKey) private var custom = DYNavTint.defaultCustom
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 5)

    var body: some View {
        List {
            Section {
                HStack {
                    Spacer()
                    preview
                    Spacer()
                }
                .listRowBackground(Color.clear)
            }
            Section {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(DYNavTint.allCases.filter { $0 != .custom }) { t in swatch(t) }
                }
                .padding(.vertical, 8)
            } header: { Text("颜色") }
            Section {
                ColorPicker(selection: Binding(
                    get: { DYNavTint.color(hex: custom) ?? Color(uiColor: .systemBlue) },
                    set: { custom = DYNavTint.hex($0); raw = DYNavTint.custom.rawValue }),
                            supportsOpacity: false) {
                    HStack(spacing: 10) {
                        Text("自定义颜色")
                        if raw == DYNavTint.custom.rawValue {
                            Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundStyle(.tint)
                        }
                    }
                }
                .accessibilityIdentifier("settings.navTint.custom")
            } footer: {
                Text("浅色底（白、黄、浅色自定义）时图标自动换成深色。")
            }
        }
        .navigationTitle("导航胶囊颜色")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 预览：一根和首页同尺寸的胶囊，背后垫一块渐变当「画面」
    private var preview: some View {
        let t = DYNavTint(rawValue: raw) ?? .black
        let glyph: Color = t.prefersDarkGlyph(custom: custom) ? Color.black : Color.white
        return ZStack {
            LinearGradient(colors: [Color(uiColor: .systemTeal), Color(uiColor: .systemIndigo)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .frame(width: 140, height: 220)
                .clipShape(RoundedRectangle(cornerRadius: 18))
            VStack(spacing: 0) {
                ForEach(["house.fill", "magnifyingglass", "bubble.left.and.bubble.right", "person.crop.circle", "ellipsis"],
                        id: \.self) { icon in
                    Image(systemName: icon)
                        .font(.system(size: 17, weight: .regular, design: .rounded))
                        .foregroundStyle(glyph.opacity(icon == "house.fill" ? 1 : 0.62))
                        .frame(width: DYConceptMetrics.width, height: DYConceptMetrics.navItemHeight)
                }
            }
            .padding(.vertical, DYConceptMetrics.navPadding)
            .modifier(DYNavTintGlass())
            .environment(\.colorScheme, .dark)
        }
        .accessibilityIdentifier("settings.navTint.preview")
    }

    private func swatch(_ t: DYNavTint) -> some View {
        let on = raw == t.rawValue
        return Button { raw = t.rawValue } label: {
            VStack(spacing: 6) {
                ZStack {
                    switch t {
                    case .clear:
                        Circle().strokeBorder(Color.secondary, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    case .rainbow:
                        Circle().fill(AngularGradient(colors: DYNavTint.rainbowColors + [DYNavTint.rainbowColors[0]],
                                                      center: .center))
                    default:
                        Circle().fill(t.solid(custom: custom) ?? Color.black)
                            .overlay(Circle().strokeBorder(Color.secondary.opacity(0.35), lineWidth: 0.5))
                    }
                    if on {
                        Image(systemName: "checkmark").font(.system(size: 14, weight: .bold))
                            .foregroundStyle(t.prefersDarkGlyph(custom: custom) || t == .clear ? Color.primary : Color.white)
                    }
                }
                .frame(width: 40, height: 40)
                .overlay(Circle().strokeBorder(on ? Color.accentColor : Color.clear, lineWidth: 2).padding(-4))
                Text(t.title).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(t.title)
        .accessibilityValue(on ? "已选择" : "")
        .accessibilityIdentifier("settings.navTint.\(t.rawValue)")
    }
}
