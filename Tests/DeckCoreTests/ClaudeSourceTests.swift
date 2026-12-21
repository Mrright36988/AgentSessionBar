import Foundation
import Testing
@testable import DeckCore

struct ResponseLogFixture {
    let home: URL
    let now = ISO8601DateFormatter().date(from: "2026-11-13T03:00:00Z")!
    var millis: Int { Int(now.timeIntervalSince1970 * 1000) }
    var context: AgentContext {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return AgentContext(home: home, now: now, calendar: calendar, hosts: HostIndex.load(home: home))
    }

    @discardableResult
    func write(_ path: String, _ data: Data) throws -> URL {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        return file
    }

    @discardableResult
    func write(_ path: String, _ text: String) throws -> URL { try write(path, Data(text.utf8)) }
}

func withResponseLogs(_ body: (ResponseLogFixture) throws -> Void) throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("deck-logs-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    try body(ResponseLogFixture(home: home))
}

@Test func claudeSourcePreservesLiveCursorAndReadsOnlyCompleteTitles() throws {
    try withResponseLogs { f in
        let source = ClaudeSource()
        try f.write(".claude/sessions/live.json", #"{"pid":\#(getpid()),"sessionId":"live","cwd":"/app","entrypoint":"claude-vscode","status":"busy","statusUpdatedAt":\#(f.millis)}"#)
        for name in ["sdk-cli", "cli"] {
            try f.write(".claude/sessions/\(name).json", #"{"pid":\#(getpid()),"sessionId":"\#(name)","cwd":"/app","entrypoint":"\#(name)"}"#)
        }
        let file = try f.write(".claude/projects/app/live.jsonl", "{\"aiTitle\":\"First\"}\n{\"aiTitle\":\"Next")
        #expect(source.sessions(in: f.context) == [SessionObservation(id: "live", cwd: "/app", title: "First", busy: true,
                                                                     activeAt: f.now, host: .cursor)])
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\"}\n".utf8))
        #expect(source.sessions(in: f.context).first?.title == "Next")
        try f.write(".claude/projects/app/live.jsonl", "{\"aiTitle\":\"New\"}\n")
        #expect(source.sessions(in: f.context).first?.title == "New")
    }
}

@Test func claudeSourceUsesDesktopNativeIDAndDoesNotInferBusyFromFileDates() throws {
    try withResponseLogs { f in
        let root = "Library/Application Support/Claude/claude-code-sessions/local/workspace"
        for (id, ago) in [("recent", 60), ("archived", 0), ("old", 7201), ("future", -30), ("running", 10)] {
            try f.write("\(root)/\(id).json", #"{"sessionId":"other","cliSessionId":"\#(id)","cwd":"/app","title":"Desktop","lastActivityAt":\#(f.millis - ago * 1000),"isArchived":\#(id == "archived")}"#)
        }
        try f.write(".claude/sessions/desktop.json", #"{"pid":\#(getpid()),"sessionId":"running","cwd":"/app","entrypoint":"claude-desktop","status":"busy","statusUpdatedAt":\#(f.millis)}"#)
        let sessions = ClaudeSource().sessions(in: f.context)
        #expect(sessions.map(\.id) == ["running", "recent"])
        #expect(sessions.first?.busy == true)
        #expect(sessions.last?.busy == nil)
        #expect(sessions.allSatisfy { $0.host == .claude && $0.title == "Desktop" })
    }
}

@Test func claudeDesktopExitClearsRunningSilentlyWhileUnknownRegistryStateDoesNot() throws {
    try withResponseLogs { f in
        let root = "Library/Application Support/Claude/claude-code-sessions/local/workspace"
        try f.write("\(root)/desktop.json", #"{"cliSessionId":"desktop","cwd":"/app","title":"Desktop","lastActivityAt":\#(f.millis - 60000)}"#)
        let path = ".claude/sessions/desktop.json"
        let file = try f.write(path, #"{"pid":\#(getpid()),"sessionId":"desktop","cwd":"/app","entrypoint":"claude-desktop","status":"busy","statusUpdatedAt":\#(f.millis - 10000)}"#)
        let registry = AgentRegistry([ClaudeSource()])
        var inbox = Inbox()
        inbox.merge(registry.sessions(in: f.context))
        #expect(inbox.ordered.first?.running == true)
        try f.write(path, "{unfinished")
        #expect(inbox.merge(registry.sessions(in: f.context)).completed.isEmpty)
        #expect(inbox.ordered.first?.running == true)
        try FileManager.default.removeItem(at: file)
        let next = registry.sessions(in: f.context)
        #expect(next.sessions[.claude]?.first?.busy == nil)
        #expect(inbox.merge(next).completed.isEmpty)
        let session = try #require(inbox.ordered.first)
        #expect(session.title == "Desktop" && inbox.state(of: session) == .idle)
    }
}

@Test func claudeSourceRequiresNativeHostLinkForSDKAndRecentTranscripts() throws {
    try withSQLiteFixture { database in
        try database.createT3("""
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('main', 'Hosted', 'p', NULL, NULL, '{}'), ('thread:delegated-task:child', 'Child', 'd', NULL, NULL, '{}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('p', 'main', 'claudeAgent', '{"nativeThreadRef":{"nativeId":"sdk"}}'),
                ('d', 'thread:delegated-task:child', 'claudeAgent', '{"nativeThreadRef":{"nativeId":"child"}}');
            """)
        try database.createOrca("""
            ('one', '{"provider":"claude","providerHandleChain":[{"handle":{"agent":"claude","nativeId":"recent"}}]}'),
            ('two', '{"provider":"claude","providerHandleChain":[{"handle":{"agent":"claude","nativeId":"old"}}]}')
            """)
        let f = ResponseLogFixture(home: database.home)
        try f.write(".claude/sessions/sdk.json", #"{"pid":\#(getpid()),"sessionId":"sdk","cwd":"/app","entrypoint":"sdk-cli","status":"idle","updatedAt":\#(f.millis)}"#)
        try f.write(".claude/sessions/child.json", #"{"pid":\#(getpid()),"sessionId":"child","cwd":"/app","entrypoint":"claude-vscode"}"#)
        for id in ["recent", "old", "unlinked"] {
            let at = id == "old" ? "2026-11-13T00:59:59Z" : "2026-11-13T02:59:59Z"
            try f.write(".claude/projects/app/\(id).jsonl", #"{"sessionId":"\#(id)","entrypoint":"claude-vscode","cwd":"/app","timestamp":"\#(at)","type":"user"}"# + "\n")
        }
        let sessions = ClaudeSource().sessions(in: f.context)
        #expect(sessions.map(\.id) == ["sdk", "recent"])
        #expect(sessions.first?.host == .t3)
        #expect(sessions.first?.title == "Hosted")
        #expect(sessions.first?.busy == false)
        #expect(sessions.last?.host == .orca)
        #expect(sessions.last?.busy == nil)
    }
}

private func claudeResponse(_ id: String, at: String = "2026-11-13T02:00:00Z", input: Int = 10) -> String {
    #"{"type":"assistant","timestamp":"\#(at)","requestId":"r","message":{"id":"\#(id)","usage":{"input_tokens":\#(input),"cache_creation_input_tokens":2,"cache_read_input_tokens":7,"output_tokens":3}}}"#
}

@Test func claudeSourceCountsDailyResponsesAcrossNestedSubagentsAndSplitEvents() throws {
    try withResponseLogs { f in
        let root = ".claude/projects/app"
        let first = claudeResponse("today", at: "2026-11-12T16:00:00.000Z")
        try f.write("\(root)/main.jsonl", [claudeResponse("before", at: "2026-11-12T15:59:59Z"), first, first,
            claudeResponse("future", at: "2026-11-13T03:00:00Z"),
            #"{"type":"assistant","timestamp":"2026-11-13T02:00:00Z","message":{"id":"synthetic","usage":{"input_tokens":0,"output_tokens":0}}}"#
        ].joined(separator: "\n"))
        try f.write("\(root)/main/subagents/nested/task/agent.jsonl", first + "\n" + claudeResponse("child"))
        try f.write("\(root)/main/tool-results/unrelated.jsonl", claudeResponse("unrelated"))
        let totals = ClaudeSource().usage(in: f.context)
        #expect(totals == DailyTokens(inputTokens: 38, cachedInputTokens: 14, outputTokens: 6, responseCount: 2))
    }
}

@Test func claudeSourceReportsMissingAndCorruptDataWithoutLosingGoodCounts() throws {
    try withResponseLogs { f in
        let source = ClaudeSource()
        #expect(source.usage(in: f.context) == nil)
        #expect(source.sessions(in: f.context).isEmpty)
        try f.write(".claude/projects/app/main.jsonl", [claudeResponse("valid"), "broken", claudeResponse("negative", input: -1),
            claudeResponse("bad-date", at: "?"), claudeResponse("overflow", input: .max)].joined(separator: "\n"))
        #expect(source.usage(in: f.context) == DailyTokens(inputTokens: 19, cachedInputTokens: 7, outputTokens: 3,
                                                         responseCount: 1, isPartial: true))
    }
}
