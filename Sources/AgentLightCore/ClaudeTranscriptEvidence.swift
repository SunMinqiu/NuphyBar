import Foundation

/// Recovery evidence from a Claude Code transcript, used only when an ending hook
/// was not delivered (for example after Esc, which emits no Stop hook).
///
/// The rule is deliberately narrow and positive: look at the latest conversation
/// record of the main session and accept only three explicit endings. Bookkeeping
/// records (titles, cost, mode, routing, latches, summaries...) are ignored rather
/// than treated as unknown work, so new Claude record types cannot block an ending.
public enum ClaudeTranscriptEvidence {
    public struct Ending: Equatable, Sendable {
        public let reason: TaskEndReason
        public let at: Double

        public init(reason: TaskEndReason, at: Double) {
            self.reason = reason
            self.at = at
        }
    }

    static let interruptMarker = "[Request interrupted by user"
    /// Local slash-command bookkeeping written as plain-string user records.
    static let localCommandPrefixes = ["<command-name>", "<local-command-stdout>", "<local-command-caveat>"]
    /// Bytes read from the end of the transcript per window.
    static let window = 256 * 1024
    /// Upper bound for one lookup. Beyond it the task stays active.
    static let maximumScan = 4 * 1024 * 1024

    public static func ending(transcript url: URL, sessionID: String) -> Ending? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return nil }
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
            if start > 0, !lines.isEmpty {
                // The first line may be cut by the window; keep it for the next window.
                carry = Data(lines.removeFirst())
            } else {
                carry = Data()
            }
            for line in lines.reversed() {
                switch classify(Data(line), sessionID: sessionID) {
                case .ignore: continue
                case .open: return nil
                case .ended(let ending): return ending
                }
            }
            end = start
        }
        return nil
    }

    enum Classification: Equatable { case ignore, open, ended(Ending) }

    static func classify(_ line: Data, sessionID: String) -> Classification {
        guard let record = try? JSONDecoder().decode(Record.self, from: line) else {
            // A partial or unknown line is not conversation evidence either way.
            return .ignore
        }
        guard record.type == "user" || record.type == "assistant" else { return .ignore }
        if record.isSidechain == true || record.isMeta == true { return .ignore }
        // Records Claude marks as transcript-only or system-originated are not user requests:
        // compaction summaries, background task notifications and local slash-command output.
        if record.isCompactSummary == true || record.isVisibleInTranscriptOnly == true
            || record.queueTranscriptOnly == true || record.promptSource == "system" { return .ignore }
        if let id = record.sessionId, id != sessionID { return .ignore }
        guard let message = record.message, let at = record.timestamp.flatMap(parseTime) else { return .open }

        if record.type == "assistant" {
            if record.isApiErrorMessage == true { return .ended(Ending(reason: .failed, at: at)) }
            if message.hasToolUse { return .open }
            switch message.stopReason {
            case "end_turn", "stop_sequence": return .ended(Ending(reason: .completed, at: at))
            default: return .open
            }
        }
        if message.texts.contains(where: { $0.hasPrefix(interruptMarker) }) {
            return .ended(Ending(reason: .interrupted, at: at))
        }
        if message.isPlainString, let text = message.texts.first,
           localCommandPrefixes.contains(where: { text.hasPrefix($0) }) { return .ignore }
        return .open
    }

    private static func parseTime(_ value: String) -> Double? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date.timeIntervalSince1970 }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)?.timeIntervalSince1970
    }

    private struct Record: Decodable {
        let type: String?
        let sessionId: String?
        let isSidechain: Bool?
        let isMeta: Bool?
        let isApiErrorMessage: Bool?
        let isCompactSummary: Bool?
        let isVisibleInTranscriptOnly: Bool?
        let queueTranscriptOnly: Bool?
        let promptSource: String?
        let timestamp: String?
        let message: Message?
    }

    struct Message: Decodable {
        let stopReason: String?
        let hasToolUse: Bool
        let texts: [String]
        let isPlainString: Bool

        enum Keys: String, CodingKey { case stopReason = "stop_reason", content }
        private struct Block: Decodable {
            let type: String?
            let text: String?
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            stopReason = try? container.decodeIfPresent(String.self, forKey: .stopReason)
            if let text = try? container.decode(String.self, forKey: .content) {
                hasToolUse = false
                texts = [text]
                isPlainString = true
                return
            }
            isPlainString = false
            if let blocks = try? container.decode([Block].self, forKey: .content) {
                hasToolUse = blocks.contains { $0.type == "tool_use" }
                texts = blocks.compactMap { $0.type == "text" ? $0.text : nil }
            } else {
                hasToolUse = false
                texts = []
            }
        }
    }
}
