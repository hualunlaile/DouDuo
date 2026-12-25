import SwiftUI

struct DYForwardContact: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let avatar: String?
    /// 1：个人；2：群聊。
    let kind: Int
    var secUid: String? = nil
}

struct DYForwardPanelAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    /// 第二行小字，只有电视那两块用
    var detail: String? = nil
    /// 变灰但还能点，点了说明原因
    var dimmed = false
}

/// 仅负责原生面板内容。父视图控制视频上方的位置、可用宽度、遮罩和发送确认。
/// 联系人与可用操作均由父视图传入；不在这里读取网页或发送消息。
struct DYClassicNativeForwardPanel: View {
    let contacts: [DYForwardContact]
    let loading: Bool
    let status: String
    let actions: [DYForwardPanelAction]
    let onContact: (DYForwardContact) -> Void
    let onAction: (String) -> Void
    let onClose: () -> Void
    var selectedID: String? = nil
    var composer: AnyView? = nil
    /// 朋友横排滑到最后的「更多」：打开搜索全部朋友（官方同款）
    var onMore: (() -> Void)? = nil
    var contactOverride: AnyView? = nil

    @ScaledMetric(relativeTo: .subheadline) private var itemWidth: CGFloat = 84
    private let avatarSize: CGFloat = 54
    private let inset = WuWeiDesign.Spacing.lg

    private static let statusNoticeKeywords = ["已复制", "失败", "未发送", "合成", "保存", "未确认", "未接受"]

    private var showsContactStatus: Bool {
        if loading { return true }
        guard !status.isEmpty else { return false }
        return selectedID != nil || Self.statusNoticeKeywords.contains { status.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if let contactOverride {
                contactOverride
            } else if contacts.isEmpty {
                contactStatus
                    .frame(maxWidth: .infinity, minHeight: avatarSize + inset * 2)
                    .padding(.horizontal, inset)
            } else {
                contactRow
                if showsContactStatus {
                    contactStatus
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, inset)
                        .padding(.top, WuWeiDesign.Spacing.md)
                }
            }

            Divider().padding(.top, 14)
            if let composer {
                composer.padding(.horizontal, inset).padding(.top, 16).padding(.bottom, 20)
            } else {
                actionRow(actions)
                    .padding(.top, 14)
                    .padding(.bottom, max(20, DYDuoMetrics.windowBottomInset + 4))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: DYBottomPanelContentHeightKey.self, value: geo.size.height)
            }
        }
        .foregroundStyle(.themeTextPrimary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.forward.panel")
    }

    private var header: some View {
        ZStack {
            Text("分享至").font(.headline).accessibilityAddTraits(.isHeader)
            HStack {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.title3.weight(.medium))
                        .frame(width: 44, height: 44)
                        .ddGlassCircle()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭分享")
                .accessibilityIdentifier("douyin.forward.close")
                Spacer()
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 16)
    }

    private var contactRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: WuWeiDesign.Spacing.sm) {
                // 只排最近联系的 10 个，其余从末尾「更多」里搜
                ForEach(Array(contacts.prefix(10))) { contact in
                    Button { onContact(contact) } label: {
                        VStack(spacing: WuWeiDesign.Spacing.sm) {
                            CachedAsyncImage(url: contact.avatar.flatMap(URL.init(string:))) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Circle()
                                    .fill(Color(uiColor: .tertiarySystemFill))
                                    .overlay {
                                        Image(systemName: contact.kind == 2 ? "person.2.fill" : "person.fill")
                                            .font(.title2)
                                            .foregroundStyle(.themeTextSecondary)
                                    }
                            }
                            .frame(width: avatarSize, height: avatarSize)
                            .clipShape(Circle())
                            .overlay(alignment: .bottomTrailing) {
                                if selectedID == contact.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color(red: 1, green: 0.17, blue: 0.33))
                                        .font(.system(size: 22, weight: .semibold))
                                        .background(.black, in: .circle).offset(x: 2, y: 2)
                                }
                            }
                            .accessibilityHidden(true)

                            Text(contact.name)
                                .font(.subheadline)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .truncationMode(.tail)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity)
                        }
                        .frame(width: itemWidth)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(contact.name)
                    .accessibilityAddTraits(selectedID == contact.id ? .isSelected : [])
                    .accessibilityHint(contact.kind == 2 ? "选择群聊，确认后发送" : "选择联系人，确认后发送")
                    .accessibilityIdentifier("douyin.forward.contact.\(contact.id)")
                }
                if let onMore {
                    Button(action: onMore) {
                        VStack(spacing: WuWeiDesign.Spacing.sm) {
                            Circle()
                                .fill(Color(uiColor: .tertiarySystemFill))
                                .overlay {
                                    Image(systemName: "ellipsis")
                                        .font(.title2.weight(.semibold))
                                        .foregroundStyle(.themeTextSecondary)
                                }
                                .frame(width: avatarSize, height: avatarSize)
                            Text("更多")
                                .font(.subheadline)
                                .frame(maxWidth: .infinity)
                        }
                        .frame(width: itemWidth)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多朋友，搜索")
                    .accessibilityIdentifier("douyin.forward.more")
                }
            }
            .padding(.horizontal, inset)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var contactStatus: some View {
        HStack(spacing: WuWeiDesign.Spacing.sm) {
            if loading {
                ProgressView()
                    .accessibilityLabel("正在加载分享联系人")
            }
            Text(statusText)
                .font(.subheadline)
                .foregroundStyle(.themeTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, WuWeiDesign.Spacing.sm)
    }

    private var statusText: String {
        if !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return status }
        return loading ? "正在加载分享联系人…" : "暂无可分享的联系人"
    }

    private func actionRow(_ row: [DYForwardPanelAction]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: WuWeiDesign.Spacing.sm) {
                ForEach(row) { action in
                    Button { onAction(action.id) } label: {
                        VStack(spacing: WuWeiDesign.Spacing.md) {
                            Image(systemName: action.symbol)
                                .font(.title2.weight(.semibold))
                                .frame(width: avatarSize, height: avatarSize)
                                .foregroundStyle(.white)
                                .background(actionColor(action.id), in: Circle())
                                .accessibilityHidden(true)
                            Text(action.title)
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(width: itemWidth)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(action.title)
                    .accessibilityIdentifier("douyin.forward.action.\(action.id)")
                }
            }
            .padding(.horizontal, inset)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("douyin.forward.actions")
    }

    private func actionColor(_ id: String) -> Color {
        switch id {
        case "private": Color(red: 0.94, green: 0.12, blue: 0.30)
        case "copy": Color(red: 0.15, green: 0.42, blue: 0.88)
        case "download": Color(red: 0.08, green: 0.50, blue: 0.31)
        case "other": Color(red: 0.52, green: 0.29, blue: 0.78)
        case "groups": Color(red: 0.86, green: 0.35, blue: 0.12)
        case "login", DTVForward.wallpaperID, DTVForward.plazaID: Color(red: 0.05, green: 0.47, blue: 0.56)
        default: Color(red: 0.32, green: 0.35, blue: 0.40)
        }
    }
}

struct DYUpstreamNativeForwardPanel: View {
    let contacts: [DYForwardContact]
    let loading: Bool
    let status: String
    let actions: [DYForwardPanelAction]
    let onContact: (DYForwardContact) -> Void
    let onAction: (String) -> Void
    let onClose: () -> Void
    var selectedID: String? = nil
    var composer: AnyView? = nil
    /// 朋友横排滑到最后的「更多」：打开搜索全部朋友（官方同款）
    var onMore: (() -> Void)? = nil
    var contactOverride: AnyView? = nil
    /// 不画自己的圆角底和阴影（外面套概念简洁的玻璃对话框）
    var bare = false
    /// 贴底的宽面板：操作按钮等分整行
    var wide = false
    /// 键盘弹着：收起联系人那排，把高度让给输入框和发送键
    var typing = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var tvActions: [DYForwardPanelAction] { actions.filter { DTVForward.isTV($0.id) } }
    private var plainActions: [DYForwardPanelAction] { actions.filter { !DTVForward.isTV($0.id) } }

    @ScaledMetric(relativeTo: .subheadline) private var itemWidth: CGFloat = 84
    private let avatarSize: CGFloat = 60
    private let inset = WuWeiDesign.Spacing.lg

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if typing, composer != nil {
                EmptyView()
            } else if let contactOverride {
                contactOverride
            } else if contacts.isEmpty {
                contactStatus
                    .frame(maxWidth: .infinity, minHeight: avatarSize + inset * 2)
                    .padding(.horizontal, inset)
            } else {
                contactRow
                if loading || !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    contactStatus
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, inset)
                        .padding(.top, WuWeiDesign.Spacing.md)
                }
            }

            if let composer {
                if !typing { Divider().padding(.vertical, 16) }
                composer.padding(.horizontal, inset)
            } else if !actions.isEmpty {
                if !tvActions.isEmpty {
                    DTVForwardTiles(actions: tvActions, onAction: onAction)
                        .padding(.horizontal, inset)
                        .padding(.top, 20)
                }
                actionRow
                    .padding(.top, wide || !tvActions.isEmpty ? 20 : inset * 2)
            }
        }
        .padding(.bottom, wide ? 20 : inset * 2)
        .foregroundStyle(.themeTextPrimary)
        .modifier(DYForwardPanelChrome(bare: bare, radius: inset * 2))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.forward.panel")
    }

    private var header: some View {
        HStack(spacing: WuWeiDesign.Spacing.md) {
            Text("分享给")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: inset * 2, height: inset * 2)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭转发面板")
            .accessibilityIdentifier("douyin.forward.close")
        }
        .padding(.leading, inset)
        .padding(.trailing, WuWeiDesign.Spacing.sm)
        .padding(.top, WuWeiDesign.Spacing.sm)
        .padding(.bottom, inset)
    }

    private var contactRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: WuWeiDesign.Spacing.sm) {
                // 只排最近联系的 10 个，其余从末尾「更多」里搜
                ForEach(Array(contacts.prefix(10))) { contact in
                    Button { onContact(contact) } label: {
                        VStack(spacing: WuWeiDesign.Spacing.sm) {
                            CachedAsyncImage(url: contact.avatar.flatMap(URL.init(string:))) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Circle()
                                    .fill(Color(uiColor: .tertiarySystemFill))
                                    .overlay {
                                        Image(systemName: contact.kind == 2 ? "person.2.fill" : "person.fill")
                                            .font(.title2)
                                            .foregroundStyle(.themeTextSecondary)
                                    }
                            }
                            .frame(width: avatarSize, height: avatarSize)
                            .clipShape(Circle())
                            .overlay(alignment: .bottomTrailing) {
                                if selectedID == contact.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color(red: 1, green: 0.17, blue: 0.33))
                                        .font(.system(size: 22, weight: .semibold))
                                        .background(.black, in: .circle).offset(x: 2, y: 2)
                                }
                            }
                            .accessibilityHidden(true)

                            Text(contact.name)
                                .font(.subheadline)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .truncationMode(.tail)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity)
                        }
                        .frame(width: itemWidth)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(contact.name)
                    .accessibilityAddTraits(selectedID == contact.id ? .isSelected : [])
                    .accessibilityHint(contact.kind == 2 ? "选择群聊，确认后发送" : "选择联系人，确认后发送")
                    .accessibilityIdentifier("douyin.forward.contact.\(contact.id)")
                }
                if let onMore {
                    Button(action: onMore) {
                        VStack(spacing: WuWeiDesign.Spacing.sm) {
                            Circle()
                                .fill(Color(uiColor: .tertiarySystemFill))
                                .overlay {
                                    Image(systemName: "ellipsis")
                                        .font(.title2.weight(.semibold))
                                        .foregroundStyle(.themeTextSecondary)
                                }
                                .frame(width: avatarSize, height: avatarSize)
                            Text("更多")
                                .font(.subheadline)
                                .frame(maxWidth: .infinity)
                        }
                        .frame(width: itemWidth)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多朋友，搜索")
                    .accessibilityIdentifier("douyin.forward.more")
                }
            }
            .padding(.horizontal, inset)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var contactStatus: some View {
        HStack(spacing: WuWeiDesign.Spacing.sm) {
            if loading {
                ProgressView()
                    .accessibilityLabel("正在加载分享联系人")
            }
            Text(statusText)
                .font(.subheadline)
                .foregroundStyle(.themeTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, WuWeiDesign.Spacing.sm)
    }

    private var statusText: String {
        if !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return status }
        return loading ? "正在加载分享联系人…" : "暂无可分享的联系人"
    }

    /// 概念版对话框（bare）挨着分享键往左长，底部横排时分享键在第 4 格，框比较窄：
    /// 原样排得下就原样；排不下先缩小一档让 4 个都露全，实在不行再横向滑（原来「其他」被切一半）
    @ViewBuilder private var actionRow: some View {
        if wide, !typeSize.isAccessibilitySize {
            actionItems(compact: false, fill: true).padding(.horizontal, WuWeiDesign.Spacing.sm)
        } else if bare {
            ViewThatFits(in: .horizontal) {
                actionItems(compact: false).padding(.horizontal, inset)
                actionItems(compact: true).padding(.horizontal, WuWeiDesign.Spacing.sm)
                ScrollView(.horizontal, showsIndicators: false) {
                    actionItems(compact: true).padding(.horizontal, WuWeiDesign.Spacing.sm)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                actionItems(compact: false).padding(.horizontal, inset)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func actionItems(compact: Bool, fill: Bool = false) -> some View {
        HStack(alignment: .top, spacing: fill ? 0 : compact ? 2 : WuWeiDesign.Spacing.sm) {
            ForEach(plainActions) { action in
                Button { onAction(action.id) } label: {
                    VStack(spacing: compact ? WuWeiDesign.Spacing.sm : WuWeiDesign.Spacing.md) {
                        Image(systemName: action.symbol)
                            .font(compact ? .title3.weight(.semibold) : .title2.weight(.semibold))
                            .frame(width: compact ? 44 : avatarSize, height: compact ? 44 : avatarSize)
                            .background(Color(uiColor: fill ? .tertiarySystemFill : .systemBackground), in: Circle())
                            .accessibilityHidden(true)
                        Text(action.title)
                            .font(compact ? .footnote : .subheadline)
                            .lineLimit(compact || fill ? 1 : nil)
                            .minimumScaleFactor(compact || fill ? 0.8 : 1)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(width: fill ? nil : compact ? 52 : itemWidth)
                    .frame(maxWidth: fill ? .infinity : nil)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(action.title)
                .accessibilityIdentifier("douyin.forward.action.\(action.id)")
            }
        }
    }
}


/// 转发卡片的底：默认圆角卡 + 浮起阴影；bare 时什么都不画（由外面的对话框负责）
private struct DYForwardPanelChrome: ViewModifier {
    let bare: Bool
    let radius: CGFloat
    func body(content: Content) -> some View {
        if bare {
            content
        } else {
            content
                .background(Color(uiColor: .secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .themeShadow(.floatingPanel)
        }
    }
}

struct DYNativeForwardPanel: View {
    let contacts: [DYForwardContact]
    let loading: Bool
    let status: String
    let actions: [DYForwardPanelAction]
    let onContact: (DYForwardContact) -> Void
    let onAction: (String) -> Void
    let onClose: () -> Void
    var selectedID: String? = nil
    var composer: AnyView? = nil
    /// 朋友横排滑到最后的「更多」：打开搜索全部朋友（官方同款）
    var onMore: (() -> Void)? = nil
    var contactOverride: AnyView? = nil
    var bare = false
    var wide = false
    var typing = false
    @AppStorage(DDChromeMode.key) private var mode = DDChromeMode.classic.rawValue
    var body: some View {
        if #available(iOS 27.1, *), DDChromeMode.isClassic(mode) {
            DYClassicNativeForwardPanel(contacts: contacts, loading: loading, status: status, actions: actions,
                                       onContact: onContact, onAction: onAction, onClose: onClose, selectedID: selectedID, composer: composer, onMore: onMore, contactOverride: contactOverride)
        } else {
            DYUpstreamNativeForwardPanel(contacts: contacts, loading: loading, status: status, actions: actions,
                                        onContact: onContact, onAction: onAction, onClose: onClose, selectedID: selectedID, composer: composer, onMore: onMore, contactOverride: contactOverride,
                                        bare: bare, wide: wide, typing: typing)
        }
    }
}
