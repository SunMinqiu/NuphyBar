import Foundation

/// Recovery evidence from a Codex rollout file, used only when an ending hook was
/// not delivered. Codex records explicit lifecycle events per turn:
/// `task_started`, `task_complete` and `turn_aborted`. The latest event for the
/// active turn decides; anything else keeps the task active.
public enum CodexRolloutEvidence {
    static let window = 256 * 1024
    static let maximumScan = 4 * 1024 * 1024

    public static func ending(rollout url: URL, turnID: String) -> ClaudeTranscriptEvidence.Ending? {
        guard !turnID.isEmpty, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return nil }
        let needle = Data(turnID.utf8)
        var end = size
        var carry = Data()
        var scanned: UInt64 = 0
        while end > 0, scanned < UInt64(maximumScan) {
            let start = end > UInt64(window) ? end - UInt64(window) : 0
            guard (try? handle.seek(toOffset: start)) != nil,
                  var chunk = try? handle.read(upToCount: Int(end - start)) else { return nil }
            scanned += end - start
            chunk.append(carry)
            var lines = chunk.split(separator: 10, omittingEmptySubsequences: true)
            if start > 0, !lines.isEmpty { carry = Data(lines.removeFirst()) } else { carry = Data() }
            for line in lines.reversed() where line.range(of: needle) != nil {
                switch classify(Data(line), turnID: turnID) {
                case .ignore: continue
                case .open: return nil
                case .ended(let ending): return ending
                }
            }
            end = start
        }
        return nil
    }

    static func classify(_ line: Data, turnID: String) -> ClaudeTranscriptEvidence.Classification {
        guard let record = try? JSONDecoder().decode(Envelope.self, from: line),
              record.type == "event_msg", record.payload.turnID == turnID,
              let kind = record.payload.type else { return .ignore }
        switch kind {
        case "task_started": return .open
        case "task_complete", "turn_aborted":
            guard let at = record.timestamp.flatMap(parseTime) else { return .open }
            return .ended(.init(reason: kind == "task_complete" ? .completed : .interrupted, at: at))
        default: return .ignore
        }
    }

    private static func parseTime(_ value: String) -> Double? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date.timeIntervalSince1970 }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)?.timeIntervalSince1970
    }

    private struct Envelope: Decodable {
        let type: String
        let timestamp: String?
        let payload: Payload
    }

    private struct Payload: Decodable {
        let type: String?
        let turnID: String?
        enum CodingKeys: String, CodingKey { case type, turnID = "turn_id" }
    }
}
