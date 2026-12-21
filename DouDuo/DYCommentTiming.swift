// 发评论时网页版会报两个耗时：从开始写到发送（comment_send_celltime）、视频这一遍播了多久（comment_video_celltime），
// 单位毫秒。写死 0 等于告诉服务器「0 秒打完字」，这里按真实操作计时。
import Foundation

struct DYCommentMeta {
    var sendCellMS: Int
    var videoCellMS: Int
    var enterFrom: String
}

@MainActor
enum DYCommentTiming {
    private static var videoStart: [String: Date] = [:]
    private static var composeStart: Date?

    /// 某个视频开始播放（每次划进来重新计）
    static func videoBegan(_ awemeID: String) {
        videoStart[awemeID] = Date()
        if videoStart.count > 50 { videoStart = videoStart.filter { Date().timeIntervalSince($0.value) < 3600 } }
    }

    /// 输入框拿到焦点 = 开始写；已在写的不重置
    static func composeBegan() {
        if composeStart == nil { composeStart = Date() }
    }

    static func meta(_ awemeID: String, enterFrom: String) -> DYCommentMeta {
        let now = Date()
        let send = composeStart.map { Int(now.timeIntervalSince($0) * 1000) } ?? 0
        let video = videoStart[awemeID].map { Int(now.timeIntervalSince($0) * 1000) } ?? 0
        composeStart = nil
        return DYCommentMeta(sendCellMS: max(0, min(send, 3_600_000)), videoCellMS: max(0, min(video, 3_600_000)),
                             enterFrom: enterFrom)
    }
}
