import Foundation
import Testing
@testable import AgentLightCore

private let session = "11111111-2222-3333-4444-555555555555"

private func line(_ fields: [String: Any]) -> String {
    var record = fields
    record["sessionId"] = record["sessionId"] ?? session
    record["timestamp"] = record["timestamp"] ?? "2026-12-14T10:00:00.000Z"
    let data = try! JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

private func assistant(_ stop: String?, blocks: [[String: Any]] = [["type": "text", "text": "done"]],
                       at: String = "2026-12-14T10:00:05.000Z", extra: [String: Any] = [:]) -> String {
    var message: [String: Any] = ["role": "assistant", "content": blocks]
    if let stop { message["stop_reason"] = stop }
    return line(["type": "assistant", "message": message, "timestamp": at].merging(extra) { $1 })
}

private func user(_ content: Any, at: String = "2026-12-14T10:00:00.000Z", extra: [String: Any] = [:]) -> String {
    line(["type": "user", "message": ["role": "user", "content": content], "timestamp": at].merging(extra) { $1 })
}

private func ending(_ lines: [String]) throws -> ClaudeTranscriptEvidence.Ending? {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".jsonl")
    defer { try? FileManager.default.removeItem(at: url) }
    try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    return ClaudeTranscriptEvidence.ending(transcript: url, sessionID: session)
}

@Test("an answered request followed only by bookkeeping records has ended")
func endTurnThroughBookkeeping() throws {
    let result = try ending([
        user("question"),
        assistant("end_turn"),
        line(["type": "system", "subtype": "turn_duration"]),
        line(["type": "atis-latch"]), line(["type": "session-owner"]), line(["type": "cost-state"]),
        line(["type": "some-future-record", "payload": ["x": 1]]),
        "{\"truncated",
    ])
    #expect(result?.reason == .completed)
    #expect(result?.at == ISO8601DateFormatter().date(from: "2026-12-14T10:00:05Z")!.timeIntervalSince1970)
}

@Test("pending tool calls, tool results and new prompts keep the task open")
func openConversation() throws {
    #expect(try ending([user("q"), assistant("tool_use", blocks: [["type": "tool_use", "name": "Bash"]])]) == nil)
    #expect(try ending([user("q"), assistant("tool_use", blocks: [["type": "tool_use"]]),
                        user([["type": "tool_result", "content": "ok"]])]) == nil)
    #expect(try ending([user("q"), assistant("end_turn"), user("next question")]) == nil)
    #expect(try ending([user("q"), assistant(nil)]) == nil)
}

@Test("Esc interruption markers end the task as interrupted")
func interruptions() throws {
    for marker in ["[Request interrupted by user]", "[Request interrupted by user for tool use]"] {
        let result = try ending([user("q"), assistant("tool_use", blocks: [["type": "tool_use"]]),
                                 user([["type": "text", "text": marker]], at: "2026-12-14T10:00:09.000Z")])
        #expect(result?.reason == .interrupted)
    }
}

@Test("API error responses end the task as failed")
func apiFailure() throws {
    let result = try ending([user("q"), assistant("stop_sequence", extra: ["isApiErrorMessage": true])])
    #expect(result?.reason == .failed)
}

@Test("subagents, other sessions, compaction, notifications and local commands are ignored")
func ignoredRecords() throws {
    let result = try ending([
        user("q"),
        assistant("end_turn"),
        assistant("tool_use", blocks: [["type": "tool_use"]], extra: ["isSidechain": true]),
        user("other", extra: ["sessionId": "99999999-2222-3333-4444-555555555555"]),
        user("<local-command-caveat>x", extra: ["isMeta": true]),
        user("<command-name>/compact</command-name>"),
        user("<local-command-stdout>Compacted</local-command-stdout>"),
        user("This session is being continued", extra: ["isCompactSummary": true, "isVisibleInTranscriptOnly": true]),
        user("<task-notification>", extra: ["promptSource": "system", "queueTranscriptOnly": true]),
    ])
    #expect(result?.reason == .completed)
}

@Test("the latest conversation record is found across read windows")
func multiWindowScan() throws {
    let padding = (0..<1500).map { _ in line(["type": "cost-state", "pad": String(repeating: "x", count: 300)]) }
    let result = try ending([user("q"), assistant("end_turn")] + padding)
    #expect(result?.reason == .completed)
}
