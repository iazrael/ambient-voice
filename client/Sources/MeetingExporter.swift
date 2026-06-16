import Foundation

/// 会议转录导出器
/// 支持导出为 Markdown 格式，保存到 ~/.we/meetings/
@MainActor
final class MeetingExporter {

    /// 导出会议转录为 Markdown 文件
    /// - Returns: 导出文件的 URL
    static func exportMarkdown(
        segments: [MeetingSegment],
        duration: TimeInterval,
        date: Date = Date()
    ) -> URL? {
        try? FileManager.default.createDirectory(at: WEDataDir.meetings, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm"
        let fileURL = WEDataDir.meetingMarkdownURL(forName: formatter.string(from: date))

        var md = "# 会议记录\n\n"
        md += "- 日期：\(formatDate(date))\n"
        md += "- 时长：\(formatDuration(duration))\n"
        md += "- 总字数：\(segments.reduce(0) { $0 + $1.text.count })\n\n"
        md += "---\n\n"

        var currentSpeaker = ""
        for segment in segments where !segment.text.isEmpty {
            let time = formatTimestamp(segment.startTime)
            let speaker = segment.speakerLabel ?? "未知"

            if speaker != currentSpeaker {
                currentSpeaker = speaker
                md += "\n### \(speaker)\n\n"
            }

            md += "`\(time)` \(segment.text)\n\n"
        }

        do {
            try md.write(to: fileURL, atomically: true, encoding: .utf8)
            Logger.log("Meeting", "Exported to \(fileURL.lastPathComponent)")
            return fileURL
        } catch {
            Logger.log("Meeting", "Export failed: \(error)")
            return nil
        }
    }

    /// 寻找 meetings 目录下最近一次的会议记录文件
    static func findLatestMeetingFile() -> URL? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: WEDataDir.meetings, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else {
            return nil
        }
        
        let mdFiles = files.filter { file in
            let name = file.lastPathComponent
            let range = NSRange(location: 0, length: name.utf16.count)
            let regex = try? NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}_\d{2}-\d{2}\.md$"#)
            return regex?.firstMatch(in: name, options: [], range: range) != nil
        }
        
        let sortedFiles = mdFiles.sorted { $0.lastPathComponent > $1.lastPathComponent }
        return sortedFiles.first
    }

    /// 从 Markdown 文件中读取并还原 MeetingResult
    static func importMarkdown(from url: URL) -> MeetingResult? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            
            // 1. 解析日期 (从文件名解析最为准确)
            let filename = url.deletingPathExtension().lastPathComponent
            let nameFormatter = DateFormatter()
            nameFormatter.dateFormat = "yyyy-MM-dd_HH-mm"
            let date = nameFormatter.date(from: filename) ?? Date()
            
            // 2. 解析时长
            let duration = parseDuration(from: content)
            
            // 3. 解析段落
            var segments: [MeetingSegment] = []
            var currentSpeakerId: String? = nil
            
            let lines = content.components(separatedBy: .newlines)
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                
                if trimmed.hasPrefix("### ") {
                    let speakerName = trimmed.replacingOccurrences(of: "### ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if speakerName.hasPrefix("说话人 ") {
                        currentSpeakerId = String(speakerName.dropFirst("说话人 ".count))
                    } else if speakerName == "未知" {
                        currentSpeakerId = nil
                    } else {
                        currentSpeakerId = speakerName
                    }
                } else if trimmed.hasPrefix("`"), let secondBacktickIndex = trimmed.dropFirst().firstIndex(of: "`") {
                    let actualSecondIndex = trimmed.index(after: secondBacktickIndex)
                    let timeStr = trimmed[trimmed.index(after: trimmed.startIndex)..<secondBacktickIndex]
                    let textStr = trimmed[trimmed.index(after: actualSecondIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
                    
                    let startTime = parseTimestamp(String(timeStr))
                    
                    let segment = MeetingSegment(
                        text: String(textStr),
                        rawText: String(textStr),
                        startTime: startTime,
                        endTime: startTime,
                        speakerId: currentSpeakerId,
                        l2Kind: .identity,
                        isFinal: true
                    )
                    segments.append(segment)
                }
            }
            
            return MeetingResult(
                segments: segments,
                duration: duration,
                audioPath: nil,
                date: date
            )
        } catch {
            Logger.log("Meeting", "Import failed: \(error)")
            return nil
        }
    }

    private static func parseDuration(from text: String) -> TimeInterval {
        guard let range = text.range(of: "时长：") else { return 0 }
        let lineStart = range.upperBound
        let remaining = text[lineStart...]
        let lineEnd = remaining.firstIndex(of: "\n") ?? remaining.endIndex
        let durationLine = String(remaining[..<lineEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        
        var hours = 0
        var minutes = 0
        var seconds = 0
        
        if let hourRange = durationLine.range(of: #"(\d+)\s*小时"#, options: .regularExpression) {
            let match = durationLine[hourRange]
            if let h = Int(match.filter { $0.isNumber }) {
                hours = h
            }
        }
        if let minRange = durationLine.range(of: #"(\d+)\s*分"#, options: .regularExpression) {
            let match = durationLine[minRange]
            if let m = Int(match.filter { $0.isNumber }) {
                minutes = m
            }
        }
        if let secRange = durationLine.range(of: #"(\d+)\s*秒"#, options: .regularExpression) {
            let match = durationLine[secRange]
            if let s = Int(match.filter { $0.isNumber }) {
                seconds = s
            }
        }
        return TimeInterval(hours * 3600 + minutes * 60 + seconds)
    }

    private static func parseTimestamp(_ str: String) -> TimeInterval {
        let parts = str.split(separator: ":").compactMap { Double($0) }
        if parts.count == 2 {
            return parts[0] * 60 + parts[1]
        } else if parts.count == 3 {
            return parts[0] * 3600 + parts[1] * 60 + parts[2]
        }
        return 0
    }


    // MARK: - 格式化

    private static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let m = Int(seconds) / 60
        let s = Int(seconds) % 60
        return String(format: "%02d:%02d", m, s)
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

    private static func formatDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy年M月d日 HH:mm"
        return f.string(from: date)
    }
}
