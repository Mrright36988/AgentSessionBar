import Foundation
import Testing
@testable import DeckCore

private let now = ISO8601DateFormatter().date(from: "2026-08-03T01:00:00Z")!
private let nowMS = Int(now.timeIntervalSince1970 * 1000)
private let midnight = nowMS - 9 * 3600 * 1000

private extension SQLiteFixture {
    var context: AgentContext {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let window = IDEWindow(pid: 1, workspaceFolders: ["/project"], ideName: "Cursor")
        return AgentContext(home: home, now: now, calendar: calendar, windows: [window], hosts: HostIndex.load(home: home))
    }

    func createOpenCode(_ rows: String) throws {
        try create(openCode, """
            CREATE TABLE session_v2(id TEXT PRIMARY KEY, parent_id TEXT, fork_session_id TEXT, directory TEXT,
                title TEXT, time_updated INTEGER, time_busy INTEGER, time_idle INTEGER, time_archived INTEGER,
                tokens_input INTEGER DEFAULT 999999);
            CREATE INDEX session_v2_parent_time_updated_idx ON session_v2(parent_id, time_updated);
            CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT, type TEXT, time_created INTEGER, data TEXT);
            CREATE INDEX session_message_time_created_idx ON session_message(time_created);
            \(rows)
            """)
    }
}

@Test func openCodeSourceDiscoversRecentMainSessionsFromExplicitStateAndHostEvidence() throws {
    try withSQLiteFixture { f in
        try f.createT3("""
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('main', 'T3 title', 'p', NULL, NULL, '{}'), ('thread:delegated-task:test', 'Hidden', 'd', NULL, NULL, '{}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('p', 'main', 'opencode', '{"nativeThreadRef":{"nativeId":"busy"}}'),
                ('d', 'thread:delegated-task:test', 'opencode', '{"nativeThreadRef":{"nativeId":"delegated"}}');
            """)
        try f.createOrca("""
            ('o', '{"provider":"opencode","conversationName":"Orca title","providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"fork"}}]}')
            """)
        try f.createOpenCode("""
            INSERT INTO session_v2(id,parent_id,fork_session_id,directory,title,time_updated,time_busy,time_idle,time_archived) VALUES
                ('busy',NULL,NULL,'/project','Native',\(nowMS),\(nowMS - 1000),\(nowMS - 3000),NULL),
                ('fork',NULL,'busy','/project','Fork',\(nowMS - 1),\(nowMS - 4000),\(nowMS - 2000),NULL),
                ('unknown',NULL,NULL,'/project','Orca',\(nowMS - 7200000),NULL,NULL,NULL),
                ('child','busy',NULL,'/project','Child',\(nowMS),\(nowMS),NULL,NULL),
                ('delegated',NULL,NULL,'/project','Delegated',\(nowMS),\(nowMS),NULL,NULL),
                ('archived',NULL,NULL,'/project','Archived',\(nowMS),\(nowMS),NULL,\(nowMS)),
                ('stale',NULL,NULL,'/project','Old',\(nowMS - 7200001),NULL,NULL,NULL),
                ('future',NULL,NULL,'/project','Future',\(nowMS + 1),NULL,NULL,NULL);
            """)
        let sessions = OpenCodeSource().sessions(in: f.context)
        #expect(sessions == [
            SessionObservation(id: "busy", cwd: "/project", title: "T3 title", busy: true,
                               activeAt: now.addingTimeInterval(-1), host: .t3, turnStartedAt: now.addingTimeInterval(-1)),
            SessionObservation(id: "fork", cwd: "/project", title: "Orca title", busy: false,
                               activeAt: now.addingTimeInterval(-2), host: .orca, turnStartedAt: now.addingTimeInterval(-4)),
            SessionObservation(id: "unknown", cwd: "/project", title: "Orca", busy: nil, activeAt: nil, host: .unknown),
        ])
    }
}

private func message(_ id: String, session: String = "main", created: Int = midnight, completed: Int? = midnight + 1,
                     response: String = "", tokens: String = #"{"input":10,"cache":{"read":4,"write":3},"output":2,"reasoning":1}"#) -> String {
    let at = completed.map(String.init) ?? "null"
    return """
        INSERT INTO session_message VALUES ('\(id)','\(session)','assistant',\(created),
            '{"time":{"completed":\(at)},"native":{"responseId":"\(response)"},"tokens":\(tokens)}');
        """
}

@Test func openCodeArchiveImmediatelyRetiresARunningSessionWithoutACompletion() throws {
    try withSQLiteFixture { f in
        try f.createOpenCode("""
            INSERT INTO session_v2(id,directory,title,time_updated,time_busy) VALUES
                ('active','/project','Task',\(nowMS - 1000),\(nowMS - 1000));
            """)
        let registry = AgentRegistry([OpenCodeSource()])
        var inbox = Inbox()
        inbox.merge(registry.sessions(in: f.context))
        #expect(inbox.ordered.first?.running == true)
        try f.create(f.openCode, "UPDATE session_v2 SET time_archived = \(nowMS) WHERE id = 'active';")
        #expect(inbox.merge(registry.sessions(in: f.context)).completed.isEmpty)
        #expect(inbox.sessions.isEmpty)
    }
}

@Test func openCodeSourceCountsCompletionsOnceAcrossMidnightChildrenAndArchives() throws {
    try withSQLiteFixture { f in
        try f.createOpenCode("""
            INSERT INTO session_v2(id,parent_id,time_archived) VALUES
                ('main',NULL,NULL), ('child','main',NULL), ('archive',NULL,\(midnight));
            \(message("before", created: midnight - 2, completed: midnight - 1, response: "yesterday"))
            \(message("copied", response: "yesterday"))
            \(message("crossing", created: midnight - 1, completed: midnight, response: "crossing"))
            \(message("first", session: "child", response: "shared"))
            \(message("copy", session: "archive", response: "shared"))
            \(message("shared", session: "archive"))
            \(message("last", created: nowMS - 2, completed: nowMS - 1))
            \(message("now", completed: nowMS))
            \(message("future", completed: nowMS + 1))
            \(message("future-created", created: nowMS + 1))
            \(message("in-flight", completed: nil))
            INSERT INTO session_message VALUES
                ('failed','main','assistant',\(midnight),'{"time":{"completed":\(midnight)},"error":{}}'),
                ('user','main','user',\(midnight),'{"time":{"completed":\(midnight)},"tokens":{"input":40,"output":99}}');
            """)
        let tokens = OpenCodeSource().usage(in: f.context)
        #expect(tokens == DailyTokens(inputTokens: 68, cachedInputTokens: 16, outputTokens: 12, responseCount: 4))
    }
}

@Test func openCodeSourceIsolatesMalformedRecordsAndProtectsTheTotal() throws {
    try withSQLiteFixture { f in
        try f.createOpenCode("""
            INSERT INTO session_message VALUES ('invalid','main','assistant',\(midnight),'{broken');
            \(message("negative", tokens: #"{"input":-1,"output":9}"#))
            \(message("fraction", tokens: #"{"input":1.5,"output":2}"#))
            \(message("malformed", response: "retry", tokens: #"{"input":1,"cache":{"read":true},"output":1}"#))
            \(message("overflow", tokens: "{\"input\":\(Int.max),\"output\":1}"))
            \(message("valid", response: "retry"))
            """)
        let before = try Data(contentsOf: f.openCode)
        let tokens = OpenCodeSource().usage(in: f.context)
        #expect(tokens == DailyTokens(inputTokens: 17, cachedInputTokens: 4, outputTokens: 3, responseCount: 1, isPartial: true))
        #expect(try Data(contentsOf: f.openCode) == before)
    }
}

@Test func openCodeSourceUsesTheMessageIDWhenThereIsNoReliableResponseID() throws {
    try withSQLiteFixture { f in
        try f.createOpenCode("""
            INSERT INTO session_message VALUES
                ('first','main','assistant',\(midnight),'{"time":{"completed":\(midnight)},"tokens":{"input":2,"output":1}}'),
                ('second','main','assistant',\(midnight),'{"native":{"responseId":0},"time":{"completed":\(midnight)},"tokens":{"input":2,"output":1}}');
            """)
        #expect(OpenCodeSource().usage(in: f.context) == DailyTokens(inputTokens: 4, outputTokens: 2, responseCount: 2))
    }
}

@Test func openCodeSourceSkipsPendingAndUnmeteredErrorsWithoutDependingOnIndexNames() throws {
    try withSQLiteFixture { f in
        try f.createOpenCode("""
            \(message("pending", completed: nil))
            INSERT INTO session_message VALUES ('failed','main','assistant',\(midnight),
                '{"time":{"completed":\(midnight)},"error":{},"tokens":{"input":0,"output":0}}');
            """)
        let source = OpenCodeSource()
        #expect(source.usage(in: f.context) == nil)
        try f.create(f.openCode, """
            DROP INDEX session_message_time_created_idx;
            CREATE INDEX renamed_time_index ON session_message(time_created);
            \(message("valid", tokens: #"{"input":160,"output":8}"#))
            """)
        let expected = DailyTokens(inputTokens: 160, outputTokens: 8, responseCount: 1)
        #expect(source.usage(in: f.context) == expected)
        try f.create(f.openCode, "DROP INDEX renamed_time_index;")
        #expect(source.usage(in: f.context) == expected)
        try f.create(f.openCode, "DROP TABLE session_message;")
        #expect(source.usage(in: f.context) == DailyTokens(isPartial: true))
    }
}

@Test func openCodeSourceSeparatesMissingCorruptAndUnsupportedDatabases() throws {
    try withSQLiteFixture { f in
        let source = OpenCodeSource()
        #expect(source.sessions(in: f.context).isEmpty)
        #expect(source.usage(in: f.context) == nil)
        #expect(!FileManager.default.fileExists(atPath: f.home.path))
        try f.create(f.openCode, "CREATE TABLE session(id TEXT, tokens_input INTEGER);")
        #expect(source.sessions(in: f.context).isEmpty)
        #expect(source.usage(in: f.context) == DailyTokens(isPartial: true))
        try Data("not a database".utf8).write(to: f.openCode)
        #expect(source.sessions(in: f.context).isEmpty)
        #expect(source.usage(in: f.context) == DailyTokens(isPartial: true))
    }
}
