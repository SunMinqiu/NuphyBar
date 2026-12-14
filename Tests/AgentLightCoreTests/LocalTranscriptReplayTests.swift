import Foundation
import Testing
@testable import AgentLightCore

// Opt-in replay against this Mac's real Claude transcripts. It reads local files
// only, writes a summary without message content, and is skipped in CI.
//   NUPHYBAR_LOCAL_REPLAY=1 swift test --filter localClaudeTranscriptReplay
@Test("replay local Claude transcripts through the narrow ending detector",
      .enabled(if: ProcessInfo.processInfo.environment["NUPHYBAR_LOCAL_REPLAY"] == "1"))
func localClaudeTranscriptReplay() throws {
    let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects")
    let days = Double(ProcessInfo.processInfo.environment["NUPHYBAR_REPLAY_DAYS"] ?? "30") ?? 30
    var rows: [String] = []
    var counts: [String: Int] = [:]
    for directory in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        for file in files where file.pathExtension == "jsonl" {
            let values = try file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let age = Date().timeIntervalSince(values.contentModificationDate ?? .distantPast)
            // Only sessions idle for 30+ minutes: they are expected to have ended.
            guard age < days * 86400, age > 1800 else { continue }
            let session = file.deletingPathExtension().lastPathComponent
            let started = Date()
            let ending = ClaudeTranscriptEvidence.ending(transcript: file, sessionID: session)
            let elapsed = Date().timeIntervalSince(started) * 1000
            let label = ending.map { "\($0.reason)" } ?? "none"
            counts[label, default: 0] += 1
            rows.append("\(session.prefix(8))\t\(values.fileSize ?? 0)\t\(label)\t\(String(format: "%.1f", elapsed))ms")
        }
    }
    rows.sort()
    let summary = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    let output = (["# \(summary) total=\(rows.count)"] + rows).joined(separator: "\n")
    try output.write(toFile: NSTemporaryDirectory() + "nuphybar-claude-replay.tsv", atomically: true, encoding: .utf8)
    print(output)
}

// Cuts real transcripts in the middle of work (after a tool call or tool result)
// and checks that the detector never reports an ending newer than the request
// being worked on. An older ending is rejected by the task board's start check.
@Test("replay mid-turn cuts of local Claude transcripts without false endings",
      .enabled(if: ProcessInfo.processInfo.environment["NUPHYBAR_LOCAL_REPLAY"] == "1"))
func localClaudeMidTurnReplay() throws {
    let root = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects")
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var cuts = 0, falseEndings = 0, olderEndings = 0
    var details: [String] = []
    for directory in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.pathExtension == "jsonl" {
            let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            guard Date().timeIntervalSince(modified ?? .distantPast) < 30 * 86400 else { continue }
            let session = file.deletingPathExtension().lastPathComponent
            let data = try Data(contentsOf: file)
            let lines = data.split(separator: 10, omittingEmptySubsequences: false)
            var offset = 0
            var promptAt: Double?
            var candidates: [(end: Int, promptAt: Double)] = []
            for raw in lines {
                offset += raw.count + 1
                guard let object = try? JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any],
                      object["sessionId"] as? String == session, object["isSidechain"] as? Bool != true,
                      let type = object["type"] as? String, type == "user" || type == "assistant",
                      let message = object["message"] as? [String: Any],
                      let time = (object["timestamp"] as? String).flatMap(formatter.date(from:)) else { continue }
                if type == "user", let text = message["content"] as? String, object["isMeta"] as? Bool != true,
                   object["isCompactSummary"] as? Bool != true, object["promptSource"] as? String != "system",
                   !text.hasPrefix("<command-name>"), !text.hasPrefix("<local-command") {
                    promptAt = time.timeIntervalSince1970
                    continue
                }
                guard let promptAt else { continue }
                let blocks = message["content"] as? [[String: Any]] ?? []
                let midWork = (type == "assistant" && message["stop_reason"] as? String == "tool_use")
                    || (type == "user" && blocks.contains { $0["type"] as? String == "tool_result" }
                        && !blocks.contains { ($0["text"] as? String)?.hasPrefix("[Request interrupted") == true })
                if midWork { candidates.append((min(offset, data.count), promptAt)) }
            }
            let stride = max(1, candidates.count / 20)
            for (index, cut) in candidates.enumerated() where index % stride == 0 {
                let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".jsonl")
                try data.prefix(cut.end).write(to: url)
                defer { try? FileManager.default.removeItem(at: url) }
                cuts += 1
                guard let ending = ClaudeTranscriptEvidence.ending(transcript: url, sessionID: session) else { continue }
                if ending.at >= cut.promptAt {
                    falseEndings += 1
                    details.append("\(session.prefix(8)) cut=\(cut.end) \(ending.reason)")
                } else {
                    olderEndings += 1
                }
            }
        }
    }
    let output = "# cuts=\(cuts) falseEndings=\(falseEndings) olderEndingsRejectedByStartCheck=\(olderEndings)\n"
        + details.joined(separator: "\n")
    try output.write(toFile: NSTemporaryDirectory() + "nuphybar-claude-midturn.tsv", atomically: true, encoding: .utf8)
    print(output)
    #expect(falseEndings == 0)
}
