import SwiftUI

/// 窗口外的轻量占位：不建播放器、不挂手势。
struct DYPagerPlaceholder: View {
    let item: DYAweme
    let showsCover: Bool
    var body: some View {
        ZStack {
            Color.black
            if showsCover, let s = item.cover ?? item.images.first, let u = URL(string: s) {
                CachedAsyncImage(url: u) { img in img.resizable().scaledToFit() } placeholder: { Color.black }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 竖滑分页的页面列表（三个分页器共用）。
struct DYPagerStack<Page: View>: View {
    let items: [DYAweme]
    let currentID: String?
    @ViewBuilder let page: (DYAweme) -> Page
    var pageAxes: Axis.Set = [.horizontal, .vertical]

    var body: some View {
        // 惰性分页：每帧只重建可见的 1–2 页（之前非惰性版本每帧把已挂载页全部重建，实测主线程一帧掉到 35–45ms）
        LazyVStack(spacing: 0) {
            ForEach(items) { item in
                page(item)
                    .containerRelativeFrame(pageAxes)
                    .id(item.id)
            }
        }
    }
}
