import Foundation

/// 持有最近一次已结束会议的 MeetingResult，供状态栏菜单生成摘要使用。
/// 仅写不读 — 读端是 StatusBarController 的菜单 enabled 判定 + 摘要动作的输入源。
///
/// Lifecycle (per spec §6.1):
/// - 写入条件：stopMeeting 成功 且 segments 非空
/// - 永不清空 — startMeeting 不影响（旧会议仍可总结）
/// - 不持久化 — 关 app 即丢
@MainActor
final class LastMeetingCache {
    static let shared = LastMeetingCache()

    private(set) var lastResult: MeetingResult?

    private init() {}

    func cache(_ result: MeetingResult) {
        lastResult = result
    }

    func clear() {
        lastResult = nil
    }
}
