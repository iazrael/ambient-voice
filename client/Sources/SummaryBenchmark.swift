import Foundation

/// 会议摘要评估 / 测试入口
/// 用法：
///   WE --bench-summary <manifest.jsonl> [--output-dir results/]
///
/// manifest 每行 JSON：
///   {
///     "id": "meeting-001",
///     "duration": 1234.5,
///     "date": "2026-06-15T18:30:00Z",   // ISO8601, 可选 — 默认当前
///     "segments": [
///       {"text": "我们讨论一下新版本发布时间", "speaker": "说话人 1", "start": 1.0},
///       {"text": "我建议下周三", "speaker": "说话人 2", "start": 4.5}
///     ]
///   }
///
/// 输出每个 id 的 json：包含 segments 计数 + summary 文本 + elapsedMs + 错误（如有）。
/// 这是 v1 测试 + 后续 A/B prompt 评估的基础设施（spec §9）。
enum SummaryBenchmark {

    @MainActor
    static func run() async {
        WEDataDir.ensureExists()
        let args = CommandLine.arguments

        guard let benchIdx = args.firstIndex(of: "--bench-summary"), benchIdx + 1 < args.count else {
            print("Usage: WE --bench-summary <manifest.jsonl> [--output-dir results/]")
            return
        }

        let manifest = args[benchIdx + 1]
        let outputDir = parseArg(args, key: "--output-dir") ?? "bench-summary-results"
        await runBatch(manifest: manifest, outputDir: outputDir)
    }

    @MainActor
    private static func runBatch(manifest: String, outputDir: String) async {
        guard let content = try? String(contentsOfFile: manifest, encoding: .utf8) else {
            print("Error: cannot read \(manifest)")
            return
        }

        try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

        let lines = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
        print("Manifest: \(manifest) (\(lines.count) entries)")
        print("Output: \(outputDir)/\n")

        let iso = ISO8601DateFormatter()

        for (i, line) in lines.enumerated() {
            guard let data = line.data(using: .utf8),
                  let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let segmentsArr = entry["segments"] as? [[String: Any]] else {
                print("[\(i+1)/\(lines.count)] SKIP: invalid line")
                continue
            }

            let id = entry["id"] as? String ?? "entry-\(i)"
            let duration = entry["duration"] as? Double ?? 0
            let date = (entry["date"] as? String).flatMap { iso.date(from: $0) } ?? Date()

            var segments: [MeetingSegment] = []
            for seg in segmentsArr {
                guard let text = seg["text"] as? String, !text.isEmpty else { continue }
                let start = seg["start"] as? Double ?? 0
                let speakerRaw = seg["speaker"] as? String
                // bench 模式下把 speaker 字符串塞进 text 前缀模拟说话人标签
                let labeled = speakerRaw.map { "[\($0)] \(text)" } ?? text
                segments.append(MeetingSegment(
                    text: labeled,
                    rawText: text,
                    startTime: start,
                    endTime: start,
                    speakerId: speakerRaw,
                    l2Kind: .skipped,
                    isFinal: true
                ))
            }

            print("[\(i+1)/\(lines.count)] \(id) (\(segments.count) segs) ...", terminator: " ")
            fflush(stdout)

            // 1) 纯函数自检 — buildPrompt 必须返回非空（除非 segments 真空）
            let (prompt, truncated, dropped) = SummaryClient.buildPrompt(segments: segments, maxChars: 16000)
            guard !prompt.isEmpty else {
                print("FAIL (buildPrompt empty)")
                continue
            }

            // 2) End-to-end — 调 LLM
            let start = CFAbsoluteTimeGetCurrent()
            let summary = await SummaryClient.shared.summarize(segments: segments)
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)

            // 3) MeetingSummaryWriter 纯函数自检
            let result = MeetingResult(
                segments: segments,
                duration: duration,
                audioPath: nil,
                date: date
            )
            let md = MeetingSummaryWriter.buildSummaryMarkdown(
                result: result,
                summary: summary ?? "<LLM FAILED>",
                generatedAt: Date()
            )
            let mdOk = md.hasPrefix("# 会议摘要") && md.contains("**源转录**")

            // 4) 输出 JSON
            let json: [String: Any] = [
                "id": id,
                "n_segments": segments.count,
                "buildPrompt_chars": prompt.count,
                "buildPrompt_truncated": truncated,
                "buildPrompt_dropped": dropped,
                "summary_chars": summary?.count ?? 0,
                "summary_ok": summary != nil,
                "markdown_ok": mdOk,
                "markdown_len": md.count,
                "elapsed_ms": elapsedMs
            ]
            let jsonData = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            let outPath = "\(outputDir)/\(id).json"
            try? jsonData?.write(to: URL(fileURLWithPath: outPath))

            print("OK summary=\(summary?.count ?? 0)ch elapsed=\(elapsedMs)ms md_ok=\(mdOk)")
        }

        print("\nDone. Results in \(outputDir)/")
    }

    private static func parseArg(_ args: [String], key: String) -> String? {
        guard let idx = args.firstIndex(of: key), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }
}
