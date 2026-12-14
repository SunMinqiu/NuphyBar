import Foundation
import Testing
@testable import AgentLightCore

private func folder() -> URL {
    FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
}

private func event(_ session: String, turn: String? = nil, _ signal: TaskSignal, at: Double,
                   provider: AgentProvider = .codex, owner: AgentProcessOwner? = nil,
                   transcript: String? = nil) -> TaskEvent {
    TaskEvent(provider: provider, sessionID: session, taskID: turn, signal: signal, at: at, owner: owner,
              transcriptPath: transcript)
}

@Test("the journal returns only complete new lines and survives truncation")
func journalReadsIncrementally() throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let journal = TaskJournal(url: dir.appending(path: "events.ndjson"))
    #expect(try journal.read(after: nil).events.isEmpty)
    try journal.append(event("a", turn: "1", .begin, at: 1))
    try journal.append(event("a", turn: "1", .end(.completed), at: 2))
    var batch = try journal.read(after: nil)
    #expect(batch.events.map(\.signal) == [.begin, .end(.completed)])
    // A partial line written by a hook that has not finished yet is left for the next read.
    let handle = try FileHandle(forWritingTo: journal.url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"provider":"codex""#.utf8))
    try handle.close()
    let partial = try journal.read(after: batch.cursor)
    #expect(partial.events.isEmpty)
    #expect(partial.cursor == batch.cursor)
    // Compaction only happens when nothing new was appended.
    #expect(try journal.compact(through: batch.cursor) == batch.cursor)
    try FileManager.default.removeItem(at: journal.url)
    try journal.append(event("b", .begin, at: 3))
    batch = try journal.read(after: batch.cursor) // replaced file: read from the start
    #expect(batch.events.map(\.sessionID) == ["b"])
    let compacted = try journal.compact(through: batch.cursor)
    #expect(compacted.offset == 0)
    try journal.append(event("c", .begin, at: 4))
    #expect(try journal.read(after: compacted).events.map(\.sessionID) == ["c"])
}

@Test("concurrent appenders never lose or interleave events")
func journalConcurrentAppends() async throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let journal = TaskJournal(url: dir.appending(path: "events.ndjson"))
    try await withThrowingTaskGroup(of: Void.self) { group in
        for writer in 0..<8 {
            group.addTask {
                for index in 0..<100 {
                    try journal.append(event("w\(writer)", turn: "t\(index)", .activity(.working), at: Double(index)))
                }
            }
        }
        try await group.waitForAll()
    }
    let batch = try journal.read(after: nil)
    #expect(batch.events.count == 800)
    #expect(batch.rejected == 0)
}

@Test("the store resumes active tasks after a restart and compacts the journal")
func storeRestartAndCompaction() throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let journal = TaskJournal(url: dir.appending(path: "events.ndjson"))
    let snapshot = dir.appending(path: "tasks.json")
    var store = TaskStore(journal: journal, snapshotURL: snapshot, ownerStatus: { _ in .alive })
    try journal.append(event("long", turn: "t", .begin, at: 1))
    // Enough finished work to cross the compaction threshold.
    var index = 0
    while (try FileManager.default.attributesOfItem(atPath: journal.url.path)[.size] as? Int ?? 0)
            < Int(TaskStore.compactionThreshold) {
        try journal.append(event("s\(index % 5)", turn: "x\(index)", .begin, at: Double(2 + index)))
        try journal.append(event("s\(index % 5)", turn: "x\(index)", .end(.completed), at: Double(2 + index) + 0.5))
        index += 1
    }
    try store.ingest(now: 10_000)
    #expect(try FileManager.default.attributesOfItem(atPath: journal.url.path)[.size] as? Int == 0)
    #expect(store.board.activeTasks.keys.map(\.sessionID) == ["long"])

    store = TaskStore(journal: journal, snapshotURL: snapshot, ownerStatus: { _ in .alive })
    #expect(store.board.activeTasks.keys.map(\.sessionID) == ["long"])
    try journal.append(event("long", turn: "t", .end(.completed), at: 10_001))
    try store.ingest(now: 10_001)
    #expect(store.board.activeTasks.isEmpty)
    #expect(store.presentation(now: 10_001).command == .complete)
}

@Test("replaying the same journal twice does not restart ended tasks")
func storeReplayIsIdempotent() throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let journal = TaskJournal(url: dir.appending(path: "events.ndjson"))
    try journal.append(event("a", turn: "1", .begin, at: 1))
    try journal.append(event("a", turn: "1", .end(.completed), at: 2))
    try journal.append(event("c", .begin, at: 3, provider: .claudeCode))
    try journal.append(event("c", .end(.completed), at: 4, provider: .claudeCode))
    let store = TaskStore(journal: journal, snapshotURL: dir.appending(path: "tasks.json"),
                          ownerStatus: { _ in .alive })
    let batch = try journal.read(after: nil)
    try store.apply(batch.events, now: 100)
    try store.apply(batch.events, now: 100) // a crash between saving and compaction replays the journal
    #expect(store.board.activeTasks.isEmpty)
}

@Test("implicit activity starts a task for agents without a request signal")
func implicitActivity() {
    var board = TaskBoard()
    board.apply(event("h", .implicitActivity(.working), at: 1, provider: .hermes), now: 1)
    #expect(board.presentation(now: 1).command == .working)
    board.apply(event("h", .implicitActivity(.waiting), at: 2, provider: .hermes), now: 2)
    #expect(board.presentation(now: 2).command == .waiting)
    board.apply(event("h", .end(.completed), at: 3, provider: .hermes), now: 3)
    board.apply(event("h", .implicitActivity(.working), at: 2.5, provider: .hermes), now: 3) // late
    #expect(board.presentation(now: 3).command == .complete)
    #expect(board.activeTasks.isEmpty)
}

@Test("log evidence ends a task only when it is newer than the task's start")
func storeEvidenceRecovery() throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let transcript = dir.appending(path: "t.jsonl")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data("x\n".utf8).write(to: transcript)
    final class Box: @unchecked Sendable { var ending: ClaudeTranscriptEvidence.Ending? }
    let box = Box()
    let store = TaskStore(journal: TaskJournal(url: dir.appending(path: "events.ndjson")),
                          snapshotURL: dir.appending(path: "tasks.json"), ownerStatus: { _ in .alive },
                          evidence: .init(claude: { _, _ in box.ending }, codex: { _, _ in nil }))
    try store.apply([event("c", .begin, at: 100, provider: .claudeCode, transcript: transcript.path)], now: 100)
    box.ending = .init(reason: .completed, at: 90) // the previous request's ending
    #expect(try store.reconcile(now: 101).ended.isEmpty)
    box.ending = .init(reason: .completed, at: 120)
    #expect(try store.reconcile(now: 121).ended.isEmpty) // file unchanged since the last look
    try Data("x\ny\n".utf8).write(to: transcript)
    let ended = try store.reconcile(now: 121).ended
    #expect(ended.map(\.reason) == [.completed])
    #expect(ended.first?.flashed == true)
}

@Test("Codex rollout evidence uses the latest lifecycle event of the active turn")
func codexRolloutEvidence() throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appending(path: "rollout.jsonl")
    func line(_ type: String, _ turn: String, _ time: String) -> String {
        #"{"timestamp":"\#(time)","type":"event_msg","payload":{"type":"\#(type)","turn_id":"\#(turn)"}}"#
    }
    let lines = [
        line("task_started", "a", "2026-12-14T10:00:00.000Z"),
        line("task_complete", "a", "2026-12-14T10:00:05.000Z"),
        line("task_started", "b", "2026-12-14T10:01:00.000Z"),
        #"{"timestamp":"2026-12-14T10:01:01.000Z","type":"response_item","payload":{"type":"message","turn_id":"b"}}"#,
        line("turn_aborted", "b", "2026-12-14T10:01:09.000Z"),
        line("task_started", "c", "2026-12-14T10:02:00.000Z"),
    ]
    try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    #expect(CodexRolloutEvidence.ending(rollout: url, turnID: "a")?.reason == .completed)
    #expect(CodexRolloutEvidence.ending(rollout: url, turnID: "b")?.reason == .interrupted)
    #expect(CodexRolloutEvidence.ending(rollout: url, turnID: "c") == nil)
    #expect(CodexRolloutEvidence.ending(rollout: url, turnID: "missing") == nil)
}
