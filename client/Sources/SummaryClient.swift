import Foundation

/// 会议摘要生成器
///
/// 读 RuntimeConfig.summaryConfig，构造 prompt，调 ModelServer，返回 LLM 摘要文本。
/// `buildPrompt` 是纯函数 — 给定 segments + maxChars，输出 prompt 字符串（按需截断）。
@MainActor
final class SummaryClient {
    static let shared = SummaryClient()

    private init() {}

    // MARK: - 纯函数：构造 LLM prompt

    /// 序列化 segments 为单字符串 prompt。格式：
    ///   [MM:SS] 说话人: 文本
    ///
    /// 当总长超过 `maxChars` 时，从**最旧**段开始丢直到达标，并在 prompt 顶部注入截断提示。
    /// 绝不静默截断 — LLM 必须看到提示。
    static func buildPrompt(
        segments: [MeetingSegment],
        maxChars: Int
    ) -> (prompt: String, truncated: Bool, droppedSegments: Int) {
        guard !segments.isEmpty else {
            return ("", false, 0)
        }

        // 每段一行："[MM:SS] 说话人: 文本"，段间空行
        var lines: [String] = []
        for seg in segments {
            let time = formatTimestamp(seg.startTime)
            let speaker = seg.speakerLabel ?? "未知"
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            lines.append("[\(time)] \(speaker): \(text)")
        }

        if lines.isEmpty {
            return ("", false, 0)
        }

        // 总长检查（段间空行用 \n\n 连接）
        let joined = lines.joined(separator: "\n\n")
        if joined.count <= maxChars {
            return (joined, false, 0)
        }

        // 截断：从最旧段开始丢
        let originalChars = joined.count
        var kept = lines
        var dropped = 0
        while !kept.isEmpty {
            let candidate = kept.joined(separator: "\n\n")
            if candidate.count <= maxChars { break }
            kept.removeFirst()
            dropped += 1
        }
        let final = kept.joined(separator: "\n\n")
        let droppedChars = originalChars - final.count
        let note = "[注:已截断最早的 \(dropped) 个段落,共 \(droppedChars) 字]\n\n"
        return (note + final, true, dropped)
    }

    // MARK: - LLM 调用编排

    /// 生成会议摘要；返回 nil = 未启用 / 失败 / 空字符串
    func summarize(segments: [MeetingSegment]) async -> String? {
        let config = RuntimeConfig.shared.summaryConfig
        guard config["enabled"] as? Bool == true else {
            Logger.log("Summary", "Disabled in config, skipping")
            return nil
        }

        let systemPrompt = (config["system_prompt"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? "你是一个会议纪要助手。"
        let model = (config["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let maxChars = config["max_chars"] as? Int ?? 16000
        let timeout = config["timeout"] as? TimeInterval ?? 60

        guard !segments.isEmpty else {
            Logger.log("Summary", "No segments, skipping")
            return nil
        }

        let (prompt, truncated, dropped) = Self.buildPrompt(segments: segments, maxChars: maxChars)
        Logger.log("Summary", "Calling LLM, model=\(model ?? "<default>"), truncated=\(truncated), dropped=\(dropped), finalChars=\(prompt.count)")

        let start = Date()
        let result = await ModelServer.shared.generate(
            prompt: prompt,
            systemPrompt: systemPrompt,
            model: model,
            timeout: timeout,
            maxTokens: 2048
        )
        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)

        guard let out = result?.trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty else {
            Logger.log("Summary", "LLM returned empty (elapsed=\(elapsedMs)ms)")
            return nil
        }
        Logger.log("Summary", "LLM returned, elapsedMs=\(elapsedMs), outChars=\(out.count)")
        return out
    }

    // MARK: - Helpers

    private static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let m = Int(seconds) / 60
        let s = Int(seconds) % 60
        return String(format: "%02d:%02d", m, s)
    }
}
