import Foundation

/// 会议摘要文件构造与写入
///
/// `buildSummaryMarkdown` 是纯函数 — 给定 result + summary + 时间戳，输出完整的 Markdown 文本。
/// `write` 是副作用层 — 负责原子写入磁盘。
/// 拆分原因：buildSummaryMarkdown 可在单元测试中验证格式；write 的 IO 失败隔离在单层。
enum MeetingSummaryWriter {

    // MARK: - 纯函数：构造摘要 Markdown

    /// 构造摘要 markdown 文本。固定结构：
    ///   # 会议摘要
    ///   - 元数据 4 行
    ///   ---
    ///   <LLM 原始输出>
    static func buildSummaryMarkdown(
        result: MeetingResult,
        summary: String,
        generatedAt: Date
    ) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy年M月d日 HH:mm"
        let dateStr = f.string(from: result.date)

        let durationStr = formatDuration(result.duration)
        let generatedStr = isoTimestamp(generatedAt)
        let sourcePath = WEDataDir.meetingMarkdownURL(
            forName: meetingFileName(for: result.date)
        ).path

        var md = "# 会议摘要\n\n"
        md += "- **日期**: \(dateStr)\n"
        md += "- **时长**: \(durationStr)\n"
        md += "- **生成时间**: \(generatedStr)\n"
        md += "- **源转录**: \(sourcePath)\n\n"
        md += "---\n\n"
        md += summary
        if !summary.hasSuffix("\n") {
            md += "\n"
        }
        return md
    }

    // MARK: - 副作用：写入磁盘

    /// 原子写入指定 URL；返回是否成功
    @discardableResult
    static func write(_ content: String, to url: URL) -> Bool {
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            Logger.log("Summary", "Saved to \(url.path)")
            return true
        } catch {
            Logger.log("Summary", "Save failed: \(error)")
            return false
        }
    }

    // MARK: - Helpers

    /// 与 MeetingExporter 一致的 `yyyy-MM-dd_HH-mm` 文件名（无后缀）
    static func meetingFileName(for date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm"
        return f.string(from: date)
    }

    /// 摘要文件名默认：`summary-<transcriptFileName>.md`
    static func defaultSummaryFileName(for date: Date) -> String {
        "summary-\(meetingFileName(for: date)).md"
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let h = Int(seconds) / 3600
        let m = (Int(seconds) % 3600) / 60
        let s = Int(seconds) % 60
        if h > 0 {
            return String(format: "%d小时%d分%d秒", h, m, s)
        }
        return String(format: "%d分%d秒", m, s)
    }

    private static func isoTimestamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: date)
    }
}
