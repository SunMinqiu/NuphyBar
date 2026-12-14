import Foundation

/// The single writer of task state. Owned by the menu bar app.
///
/// Hook processes only append events to the journal. The store reads new events,
/// reduces them into the in-memory board, persists a small snapshot so a restart
/// resumes active tasks, and runs evidence-based recovery for active tasks.
public final class TaskStore {
    public struct Snapshot: Codable, Equatable {
        public var board: TaskBoard
        public var cursor: TaskJournal.Cursor?
    }

    public struct Evidence: Sendable {
        public var claude: @Sendable (URL, String) -> ClaudeTranscriptEvidence.Ending?
        public var codex: @Sendable (URL, String) -> ClaudeTranscriptEvidence.Ending?

        public init(claude: @escaping @Sendable (URL, String) -> ClaudeTranscriptEvidence.Ending? = {
                        ClaudeTranscriptEvidence.ending(transcript: $0, sessionID: $1) },
                    codex: @escaping @Sendable (URL, String) -> ClaudeTranscriptEvidence.Ending? = {
                        CodexRolloutEvidence.ending(rollout: $0, turnID: $1) }) {
            self.claude = claude
            self.codex = codex
        }
    }

    public struct Change: Equatable, Sendable {
        public var accepted: Int = 0
        public var ended: [TaskEnded] = []
        public var changed: Bool { accepted > 0 || !ended.isEmpty }
    }

    /// Compact the journal once this many bytes have been consumed.
    static let compactionThreshold: UInt64 = 256 * 1024

    public let journal: TaskJournal
    public let snapshotURL: URL
    private let ownerStatus: (AgentProcessOwner) -> AgentOwnerStatus
    private let evidence: Evidence
    private let diagnostics: RecoveryDiagnostics?
    public private(set) var board = TaskBoard()
    private var cursor: TaskJournal.Cursor?
    /// Last observed size and modification time of each evidence file.
    private var evidenceStamps: [AgentSessionKey: String] = [:]

    public init(journal: TaskJournal = TaskJournal(),
                snapshotURL: URL = TaskJournal.defaultDirectory.appending(path: "tasks-v3.json"),
                ownerStatus: @escaping (AgentProcessOwner) -> AgentOwnerStatus = { $0.status() },
                evidence: Evidence = Evidence(),
                diagnostics: RecoveryDiagnostics? = nil) {
        self.journal = journal
        self.snapshotURL = snapshotURL
        self.ownerStatus = ownerStatus
        self.evidence = evidence
        self.diagnostics = diagnostics
        if let data = try? Data(contentsOf: snapshotURL),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            board = snapshot.board
            cursor = snapshot.cursor
        }
    }

    /// Applies events appended by hooks since the last call.
    @discardableResult
    public func ingest(now: Double) throws -> Change {
        let batch = try journal.read(after: cursor)
        var change = Change()
        for event in batch.events { record(event, now: now, into: &change) }
        if batch.rejected > 0 {
            diagnostics?.recordAsync("journal.rejected", fields: ["lines": String(batch.rejected)])
        }
        let moved = batch.cursor != cursor
        cursor = batch.cursor
        if change.changed || moved { try save() }
        if let current = cursor, current.offset >= Self.compactionThreshold {
            cursor = try journal.compact(through: current)
            if cursor != current { try save() }
        }
        return change
    }

    /// Applies events produced inside the app, for example by an adapter that polls an agent
    /// without hooks.
    @discardableResult
    public func apply(_ events: [TaskEvent], now: Double) throws -> Change {
        var change = Change()
        for event in events { record(event, now: now, into: &change) }
        if change.changed { try save() }
        return change
    }

    /// Ends active tasks only with evidence: the exact owner exited, or (fallback for a lost
    /// end signal) the agent's own log records an ending newer than the task's start. A log is
    /// read only when it changed since the last look. No evidence keeps the task active.
    @discardableResult
    public func reconcile(now: Double) throws -> Change {
        var change = Change()
        let exited = board.endTasks(now: now, ownerStatus: ownerStatus)
        for ended in exited { log(ended, source: "owner-exit", now: now) }
        change.ended += exited

        for (key, task) in board.activeTasks {
            guard let path = task.transcriptPath, !path.isEmpty else { continue }
            let url = URL(fileURLWithPath: path)
            guard let stamp = Self.stamp(url), evidenceStamps[key] != stamp else { continue }
            evidenceStamps[key] = stamp
            let found: ClaudeTranscriptEvidence.Ending?
            switch key.provider {
            case .claudeCode: found = evidence.claude(url, key.sessionID)
            case .codex: found = task.taskID.flatMap { evidence.codex(url, $0) }
            default: found = nil
            }
            guard let found, found.at >= task.beganAt,
                  let ended = board.endFromEvidence(key, taskID: task.taskID, reason: found.reason,
                                                    at: found.at, now: now) else { continue }
            log(ended, source: "log-evidence", now: now)
            change.ended.append(ended)
        }
        evidenceStamps = evidenceStamps.filter { board.activeTasks[$0.key] != nil }
        if change.changed { try save() }
        return change
    }

    public func presentation(now: Double) -> TaskBoardPresentation {
        board.presentation(now: now)
    }

    // MARK: Private

    private func record(_ event: TaskEvent, now: Double, into change: inout Change) {
        let result = board.apply(event, now: now)
        if result.changed { change.accepted += 1 }
        change.ended += result.ended
        if case .begin = event.signal, result.changed {
            diagnostics?.recordAsync("task.began", fields: fields(event.key, extra: [
                "delay_ms": String(Int(max(0, now - event.at) * 1000)),
                "nested": String(event.nested),
            ]))
        }
        if case .implicitActivity = event.signal, result.changed, board.activeTasks[event.key]?.beganAt == event.at {
            diagnostics?.recordAsync("task.began", fields: fields(event.key, extra: [
                "delay_ms": String(Int(max(0, now - event.at) * 1000)), "implicit": "true",
            ]))
        }
        for ended in result.ended { log(ended, source: "signal", now: now, emittedAt: event.at) }
    }

    private func log(_ ended: TaskEnded, source: String, now: Double, emittedAt: Double? = nil) {
        var extra = [
            "reason": ended.reason.rawValue, "source": source, "flash": String(ended.flashed),
            "duration_s": String(Int(max(0, (emittedAt ?? now) - ended.task.beganAt))),
        ]
        if let emittedAt { extra["delay_ms"] = String(Int(max(0, now - emittedAt) * 1000)) }
        diagnostics?.recordAsync("task.ended", fields: fields(ended.key, extra: extra))
    }

    private func fields(_ key: AgentSessionKey, extra: [String: String]) -> [String: String] {
        extra.merging(["provider": key.provider.rawValue,
                       "session": RecoveryDiagnostics.anonymousID(key.sessionID)]) { $1 }
    }

    private func save() throws {
        let data = try JSONEncoder().encode(Snapshot(board: board, cursor: cursor))
        try FileManager.default.createDirectory(at: snapshotURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: snapshotURL, options: .atomic)
    }

    private static func stamp(_ url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let date = values.contentModificationDate else { return nil }
        return "\(size):\(date.timeIntervalSince1970)"
    }
}

/// Serializes all task state work off the main thread. The menu bar app owns one engine.
public actor TaskEngine {
    private let store: TaskStore

    public init(journal: TaskJournal = TaskJournal(),
                snapshotURL: URL = TaskJournal.defaultDirectory.appending(path: "tasks-v3.json"),
                ownerStatus: @escaping @Sendable (AgentProcessOwner) -> AgentOwnerStatus = { $0.status() },
                evidence: TaskStore.Evidence = TaskStore.Evidence(),
                diagnostics: RecoveryDiagnostics? = nil) {
        store = TaskStore(journal: journal, snapshotURL: snapshotURL, ownerStatus: ownerStatus,
                          evidence: evidence, diagnostics: diagnostics)
    }

    public func ingest(now: Double) throws -> TaskStore.Change {
        try store.ingest(now: now)
    }

    public func reconcile(now: Double) throws -> TaskStore.Change {
        var change = try store.ingest(now: now)
        let recovered = try store.reconcile(now: now)
        change.accepted += recovered.accepted
        change.ended += recovered.ended
        return change
    }

    /// Events produced inside the app by adapters for agents without hooks.
    public func apply(_ events: [TaskEvent], now: Double) throws -> TaskStore.Change {
        guard !events.isEmpty else { return TaskStore.Change() }
        return try store.apply(events, now: now)
    }

    public func presentation(now: Double) -> TaskBoardPresentation {
        store.presentation(now: now)
    }

    public func board() -> TaskBoard {
        store.board
    }
}
