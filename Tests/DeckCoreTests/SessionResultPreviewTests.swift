import Foundation
import Testing
@testable import DeckCore

private let now = ISO8601DateFormatter().date(from: "2026-11-13T04:01:00Z")!
private let end = Int(now.timeIntervalSince1970 * 1000) - 1000
private let database = """
    CREATE TABLE session_v2(id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT,
        time_updated INTEGER, time_busy INTEGER, time_idle INTEGER, time_archived INTEGER, idle_outcome TEXT);
    CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT, seq INTEGER, type TEXT, time_created INTEGER, data TEXT);
    CREATE UNIQUE INDEX message_seq ON session_message(session_id, seq);
    INSERT INTO session_v2 VALUES
        ('main', NULL, '/project', 'Task', \(end), \(end - 3000), \(end), NULL, 'succeeded'),
        ('child', 'main', '/project', 'Child', \(end), \(end - 3000), \(end), NULL, 'succeeded'),
        ('archive', NULL, '/project', 'Old', \(end), \(end - 3000), \(end), \(end), 'succeeded');
    INSERT INTO session_message VALUES
        ('old','main',10,'assistant',\(end - 2000),'{"finish":"stop","content":[{"type":"text","text":"earlier"}]}'),
        ('reply','main',80,'assistant',\(end - 1000),
            '{"finish":"stop","time":{"completed":\(end - 1)},"tokens":{"input":3,"output":2},"content":[
                {"type":"reasoning","text":"private"},{"type":"tool","text":"output"},
                {"type":"text","text":"  Fixed\\n  two\\tissues  "}]}'),
        ('idle','main',120,'idle',\(end),'{"outcome":"succeeded"}');
    """

@Test func openCodeResultPreviewProjectsOnlyTheFinalPublicText() throws {
    try withSQLiteFixture { f in
        try f.create(f.openCode, database)
        let context = AgentContext(home: f.home, now: now)
        let source = OpenCodeSource()
        let batch = source.sessionBatch(in: context)
        #expect(batch.sessions == [SessionObservation(id: "main", cwd: "/project", title: "Task", busy: false,
            activeAt: now.addingTimeInterval(-1), host: .unknown, resultPreview: "Fixed two issues",
            turnStartedAt: now.addingTimeInterval(-4))])
        #expect(batch.retired == ["archive"])
        #expect(source.usage(in: context) == DailyTokens(inputTokens: 3, outputTokens: 2, responseCount: 1))
    }
}

@Test func openCodeRecognizesAWholeTurnBetweenScansOnlyWithANewBusyTime() throws {
    try withSQLiteFixture { f in
        try f.create(f.openCode, database)
        let registry = AgentRegistry([OpenCodeSource()])
        func snapshot(_ offset: TimeInterval) -> AgentScan {
            registry.sessions(in: AgentContext(home: f.home, now: now.addingTimeInterval(offset)))
        }
        var inbox = Inbox()
        #expect(inbox.merge(snapshot(0)).completed.isEmpty)
        try f.create(f.openCode, """
            UPDATE session_v2 SET title = 'Renamed', time_updated = \(end + 2000), time_idle = \(end + 2000) WHERE id = 'main';
            UPDATE session_message SET time_created = \(end + 2000) WHERE id = 'idle';
            UPDATE session_message SET data = json_set(data, '$.content[#-1].text', 'Edited') WHERE id = 'reply';
            """)
        let edit = snapshot(5)
        #expect(edit.sessions[.opencode]?.first?.resultPreview == "Edited")
        #expect(inbox.merge(edit).completed.isEmpty)
        #expect(inbox.ordered.first?.lastMessage == nil)
        try f.create(f.openCode, """
            UPDATE session_v2 SET time_updated = \(end + 9000), time_busy = \(end + 7000), time_idle = \(end + 9000) WHERE id = 'main';
            INSERT INTO session_message VALUES
                ('next','main',140,'assistant',\(end + 8000),'{"finish":"stop","content":[{"type":"text","text":"Done"}]}'),
                ('end','main',170,'idle',\(end + 9000),'{"outcome":"succeeded"}');
            """)
        let next = snapshot(10)
        #expect(inbox.merge(next).completed.map(\.lastMessage) == ["Done"])
        #expect(inbox.merge(next).completed.isEmpty)
        #expect(inbox.visibleSessions(in: .doneUnread).map(\.lastMessage) == ["Done"])
    }
}

@Test func openCodeResultPreviewRejectsUnprovenTerminalsAndNeverSearchesBack() throws {
    for change in [
        "UPDATE session_v2 SET idle_outcome = 'failed'",
        "UPDATE session_v2 SET time_busy = time_idle + 1",
        "UPDATE session_v2 SET time_busy = time_idle - 10",
        "UPDATE session_message SET data = json_set(data, '$.outcome', 'failed') WHERE id = 'idle'",
        "UPDATE session_message SET time_created = time_created - 1 WHERE id = 'idle'",
        "UPDATE session_message SET type = 'user' WHERE id = 'reply'",
        "UPDATE session_message SET data = '{broken' WHERE id = 'reply'",
        "UPDATE session_message SET data = json_set(data, '$.time.completed', 1) WHERE id = 'reply'",
        "UPDATE session_message SET data = json_set(data, '$.finish', 'tool-calls') WHERE id = 'reply'",
        "UPDATE session_message SET data = json_set(data, '$.error', json('{}')) WHERE id = 'reply'",
        "UPDATE session_message SET data = json_remove(data, '$.content[#-1]') WHERE id = 'reply'",
        "UPDATE session_message SET data = json_set(data, '$.content[#-1].text', '   ') WHERE id = 'reply'",
        "INSERT INTO session_message VALUES ('next','main',140,'user',\(end),'{}')",
    ] {
        try withSQLiteFixture { f in
            try f.create(f.openCode, database + change)
            let sessions = OpenCodeSource().sessions(in: AgentContext(home: f.home, now: now))
            #expect(sessions.map(\.id) == ["main"])
            #expect(sessions.first?.resultPreview == nil, "\(change)")
        }
    }
}

@Test func openCodeResultPreviewIsOptionalForOlderSchemas() throws {
    for change in ["ALTER TABLE session_v2 RENAME COLUMN idle_outcome TO old_outcome;",
                   "ALTER TABLE session_message RENAME COLUMN seq TO old_seq;", "DROP TABLE session_message;"] {
        try withSQLiteFixture { f in
            try f.create(f.openCode, database + change)
            let batch = OpenCodeSource().sessionBatch(in: AgentContext(home: f.home, now: now))
            #expect(batch.sessions.map(\.id) == ["main"])
            #expect(batch.sessions.first?.busy == false)
            #expect(batch.sessions.first?.resultPreview == nil)
            #expect(batch.retired == ["archive"])
        }
    }
}

private func meta(_ id: String, role: String = "user") -> String {
    #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"/project","originator":"T3 Code","source":"vscode","thread_source":"\#(role)"}}"#
}

private func event(_ type: String, turn: String = "current", thread: String = "owner", message: String = "ignore",
                   at offset: TimeInterval = -30) -> String {
    let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(offset))
    return #"{"type":"event_msg","timestamp":"\#(stamp)","payload":{"type":"\#(type)","thread_id":"\#(thread)","turn_id":"\#(turn)","last_agent_message":"\#(message)"}}"#
}

private func writeRollout(in home: URL, lines: [String], file: String = "main", age: TimeInterval = 0) throws {
    let url = home.appendingPathComponent(".codex/sessions/\(file).jsonl")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(lines.joined(separator: "\n").utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
}

@Test func codexFastTurnReplacesReadOrUnreadResultsAndInvalidatesOnlyTheOldToken() throws {
    try withSQLiteFixture { f in
        let registry = AgentRegistry([CodexSource()])
        func snapshot(_ lines: [String], age: TimeInterval) throws -> AgentScan {
            try writeRollout(in: f.home, lines: [meta("owner")] + lines, age: age)
            return registry.sessions(in: AgentContext(home: f.home, now: now.addingTimeInterval(-age)))
        }
        let key = Session.key(tool: .codex, nativeID: "owner")
        let start = [event("task_started", at: -11)]
        let first = start + [event("task_complete", message: "A", at: -8)]
        let second = first + [event("task_started", turn: "next", at: -4),
                              event("task_complete", turn: "next", message: "B", at: -2)]
        var original = Inbox()
        original.merge(try snapshot(start, age: 10))
        let firstScan = try snapshot(first, age: 5)
        let a = try #require(original.merge(firstScan).completed.first)
        #expect(a.lastMessage == "A")
        let secondScan = try snapshot(second, age: 0)
        #expect(secondScan.sessions[.codex]?.first?.turnStartedAt == now.addingTimeInterval(-4))
        var cold = Inbox()
        #expect(cold.merge(secondScan).completed.isEmpty && cold.visibleSessions(in: .doneUnread).isEmpty)
        for read in [false, true] {
            var inbox = original
            if read { inbox.markRead(key) }
            let next = inbox.merge(secondScan)
            #expect(next.completed.map(\.lastMessage) == ["B"])
            #expect(inbox.visibleSessions(in: .doneUnread).map(\.lastMessage) == ["B"])
            inbox.markRead(key)
            #expect(inbox.merge(firstScan).completed.isEmpty && inbox.merge(secondScan).completed.isEmpty)
            #expect(inbox.sessions[key]?.lastMessage == "B" && inbox.sessions[key]?.unread == false)
            let oldUndo = inbox.restoreUnread(key, observedAt: a.stateObservedAt)
            let newUndo = inbox.restoreUnread(key, observedAt: next.completed.first?.stateObservedAt)
            #expect(!oldUndo && newUndo)
        }
    }
}

@Test func codexResultPreviewFollowsTheCachedActivityAndClearsOnRestart() throws {
    try withSQLiteFixture { f in
        let text = "  Ready\\n\\t" + String(repeating: "答", count: 500)
        let lines = [meta("owner"), event("task_started"), event("task_complete", message: text)]
        try writeRollout(in: f.home, lines: lines, age: 10)
        try writeRollout(in: f.home, lines: [meta("child", role: "subagent"), event("task_complete", thread: "child")], file: "child")
        let source = CodexSource()
        let context = AgentContext(home: f.home, now: now)
        let sessions = source.sessions(in: context)
        #expect(sessions.map(\.id) == ["owner"])
        let preview = try #require(sessions.first?.resultPreview)
        #expect(preview.hasPrefix("Ready 答") && preview.count <= 160)
        #expect(source.sessions(in: context) == sessions)
        try writeRollout(in: f.home, lines: [meta("replacement")], age: 10)
        let replacement = try #require(source.sessions(in: context).first)
        #expect(replacement.id == "replacement" && replacement.resultPreview == nil)
        try writeRollout(in: f.home, lines: lines + [event("task_started", turn: "next"), event("task_complete")])
        let next = try #require(source.sessions(in: context).first)
        #expect(next.busy == true && next.resultPreview == nil)
    }
}

@Test func codexResultPreviewIgnoresCopiesAbortsAndMissingText() throws {
    for (tail, running) in [
        (event("turn_aborted"), false), (event("task_aborted"), false),
        (event("task_complete", thread: "parent"), true), (event("agent_message"), true),
        (meta("parent") + "\n" + event("task_complete"), true),
        (event("task_complete", message: "  "), false),
        (#"{"type":"event_msg","timestamp":"2026-11-13T04:00:45Z","payload":{"type":"task_complete","turn_id":"current","last_agent_message":{}}}"#, false),
    ] {
        try withSQLiteFixture { f in
            try writeRollout(in: f.home, lines: [meta("owner"), event("task_complete", turn: "old"), event("task_started"), tail])
            let session = try #require(CodexSource().sessions(in: AgentContext(home: f.home, now: now)).first)
            #expect(session.busy == running && session.resultPreview == nil, "\(tail)")
        }
    }
}
