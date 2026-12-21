import DeckCore
import Foundation
import Testing

private let now = Date(timeIntervalSince1970: 1_798_000_000)

private extension SQLiteFixture {
    var profile: URL { orca.deletingLastPathComponent().appendingPathComponent("profiles/local-default/profile-state.db") }

    func createBots(_ payload: String) throws {
        try create(profile, """
            CREATE TABLE profile_state_documents(domain TEXT PRIMARY KEY, payload TEXT);
            INSERT INTO profile_state_documents VALUES ('bots', '\(payload)');
            """)
    }

    func createChats(_ rows: String) throws {
        try create(openCode, """
            CREATE TABLE session_v2(id TEXT PRIMARY KEY, directory TEXT, parent_id TEXT, title TEXT,
                time_updated INTEGER DEFAULT \(Int(now.timeIntervalSince1970 * 1000)), time_busy INTEGER,
                time_idle INTEGER, time_archived INTEGER);
            INSERT INTO session_v2(id,directory) VALUES \(rows);
            """)
    }

    func scan(_ offset: TimeInterval) -> AgentScan {
        let context = AgentContext(home: home, now: now.addingTimeInterval(offset), hosts: HostIndex.load(home: home))
        return AgentRegistry([OpenCodeSource(), CodexSource()]).sessions(in: context)
    }
}

@Test func orcaBotHomesMatchChatIDsAcrossAgentsAndRefreshNamesWithoutActivity() throws {
    try withSQLiteFixture { f in
        try f.createOrca("""
            ('first', '{"provider":"opencode","conversationName":"Home",
                "providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"shared"}}]}'),
            ('second', '{"provider":"opencode","conversationName":"Home","botContextKeys":{"test":true},
                "providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"other"}}]}'),
            ('third', '{"provider":"codex","conversationName":"Home",
                "providerHandleChain":[{"handle":{"provider":"codex","threadId":"shared"}}]}')
            """)
        try f.createBots("""
            [{"chatSessionId":"second","name":"Fixture B"},{"chatSessionId":"first","name":"  Fixture A  "},
             {"chatSessionId":"third","name":"Fixture C"},{"chatSessionId":"shared","name":"Wrong ID"}]
            """)
        try f.createChats("('shared','/work/bot-9'), ('other','/work/bot-8')")
        let file = f.home.appendingPathComponent(".codex/sessions/fixture.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let meta = #"{"type":"session_meta","payload":{"id":"shared","cwd":"/work/bot-7","originator":"orca_desktop"}}"#
        try Data(meta.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)

        var inbox = Inbox()
        inbox.merge(f.scan(0))
        let first = try #require(inbox.sessions[Session.key(tool: .opencode, nativeID: "shared")])
        let second = try #require(inbox.sessions[Session.key(tool: .opencode, nativeID: "other")])
        let codex = try #require(inbox.sessions[Session.key(tool: .codex, nativeID: "shared")])
        #expect([first, second, codex].allSatisfy { $0.displayTitle == "Orca" && $0.title == "Home" && $0.host == .orca })
        #expect(first.displaySubtitle == "OpenCode · Orca · Fixture A")
        #expect(second.displaySubtitle == "OpenCode · Orca · Fixture B")
        #expect(codex.displaySubtitle == "Codex · Orca · Fixture C")
        #expect(first.nativeID == "shared" && first.cwd == "/work/bot-9" && first.project == "bot-9")
        #expect(codex.sourceLabel == "Codex · Orca" && codex.host.target == AgentHost.orca.target && !codex.canQueue)

        try f.create(f.profile, "BEGIN EXCLUSIVE") {
            inbox.merge(f.scan(2))
            #expect(inbox.sessions[first.id] == first && inbox.sessions[codex.id] == codex)
        }
        try f.create(f.profile, "UPDATE profile_state_documents SET payload=json_set(payload,'$[1].name','Renamed')")
        inbox.merge(f.scan(5))
        #expect(inbox.sessions[first.id]?.displaySubtitle == "OpenCode · Orca · Renamed")
        #expect(inbox.sessions[first.id]?.updatedAt == first.updatedAt)
        #expect(inbox.sessions[second.id] == second)
        let hook = HookEnvelope(tool: .codex, event: "SessionStart", wait: false, payload: .object(["session_id": .string("shared")]))
        inbox.apply(hook, host: .t3, at: now.addingTimeInterval(6))
        #expect(inbox.sessions[codex.id]?.displayTitle == "Home")
        #expect(inbox.sessions[codex.id]?.displaySubtitle == "Codex · T3 Code · bot-7")
    }
}

@Test func orcaCodexThreadHandlesRequireMatchingPairsAndRespectProvenResumes() throws {
    try withSQLiteFixture { f in
        try f.createOrca("""
            ('thread', '{"provider":"codex","lease":{"provenHandleLinkId":"current"},"providerHandleChain":[
                {"handle":{"agent":"codex","nativeId":"before"}},
                {"linkId":"current","handle":{"provider":"codex","threadId":"shared"}},
                {"handle":{"provider":"codex","threadId":"after"}},
                {"handle":{"provider":"opencode","threadId":"foreign"}},
                {"handle":{"provider":"codex","nativeId":"unpaired"}},
                {"handle":{"agent":"codex","threadId":"unpaired"}}]}'),
            ('legacy', '{"provider":"codex","providerHandleChain":[{"handle":{"agent":"codex","nativeId":"legacy"}}]}'),
            ('other', '{"provider":"opencode","providerHandleChain":[
                {"handle":{"provider":"codex","threadId":"wrong-record"}},
                {"handle":{"provider":"opencode","threadId":"unsupported"}}]}')
            """)
        let index = HostIndex.load(home: f.home)
        #expect(index.host(for: .codex, id: "shared") == .orca)
        #expect(index.host(for: .codex, id: "legacy") == .orca)
        #expect(index.excludes(.codex, id: "before") && index.excludes(.codex, id: "after"))
        for id in ["foreign", "unpaired", "wrong-record", "unsupported"] {
            for tool in [Tool.codex, .opencode] {
                #expect(index.host(for: tool, id: id) == nil && !index.excludes(tool, id: id))
            }
        }
    }
}

@Test func orcaOnlyRelabelsBotHomeAndFallsBackToTheFolderWithoutAName() throws {
    try withSQLiteFixture { f in
        try f.createOrca("""
            ('bot', '{"provider":"opencode","conversationName":"Home","botContextKeys":{"test":true},
                "providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"a"}}]}'),
            ('plain', '{"provider":"opencode","conversationName":"Home",
                "providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"b"}}]}'),
            ('task', '{"provider":"opencode","conversationName":"Release notes","botContextKeys":{"test":true},
                "providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"c"}}]}'),
            ('empty', '{"provider":"opencode","conversationName":"Home",
                "providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"d"}}]}')
            """)
        try f.createChats("('a','/work/bot-9'), ('b','/work/bot-9'), ('c','/work/bot-8'), ('d','/work/actual-folder')")
        var inbox = Inbox()
        func session(_ id: String) -> Session? { inbox.sessions[Session.key(tool: .opencode, nativeID: id)] }
        inbox.merge(f.scan(0))
        #expect(!FileManager.default.fileExists(atPath: f.profile.path))
        #expect(session("a")?.displayTitle == "Orca" && session("a")?.displaySubtitle == "OpenCode · Orca · bot-9")
        #expect(session("b")?.displayTitle == "Home")

        try f.createBots(#"[{"chatSessionId":"task","name":"Fixture"},{"chatSessionId":"empty","name":"  "}]"#)
        try f.create(f.profile, #"INSERT INTO profile_state_documents VALUES ('other','[{"chatSessionId":"plain","name":"Wrong domain"}]')"#)
        inbox.merge(f.scan(5))
        #expect(session("b")?.displayTitle == "Home" && session("b")?.displaySubtitle == "OpenCode · Orca · bot-9")
        #expect(session("c")?.displayTitle == "Release notes" && session("c")?.displaySubtitle == "OpenCode · Orca · bot-8")
        #expect(session("d")?.displayTitle == "Orca" && session("d")?.displaySubtitle == "OpenCode · Orca · actual-folder")
        try f.create(f.profile, "UPDATE profile_state_documents SET payload='{invalid' WHERE domain='bots'")
        inbox.merge(f.scan(10))
        #expect(session("a")?.displayTitle == "Orca" && session("d")?.displayTitle == "Home")
    }
}

@Test func competingOrcaBotOwnersClearThePreviousAliasAndJumpTarget() throws {
    try withSQLiteFixture { f in
        try f.createOrca("""
            ('one', '{"provider":"opencode","conversationName":"Home","providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"same"}}]}')
            """)
        try f.createChats("('same','/work/project')")
        try f.createBots(#"[{"chatSessionId":"one","name":"Fixture A"},{"chatSessionId":"two","name":"Fixture B"}]"#)
        var inbox = Inbox()
        inbox.merge(f.scan(0))
        #expect(inbox.ordered.first?.displaySubtitle == "OpenCode · Orca · Fixture A")
        try f.create(f.profile, "BEGIN EXCLUSIVE") {
            try f.create(f.orca, "UPDATE agent_session_records SET session_id='changed'")
            inbox.merge(f.scan(2))
            #expect(inbox.ordered.first?.displayTitle == "Home")
            #expect(inbox.ordered.first?.displaySubtitle == "OpenCode · Orca · project")
        }
        try f.create(f.orca, "UPDATE agent_session_records SET session_id='one'")
        inbox.merge(f.scan(3))
        #expect(inbox.ordered.first?.displaySubtitle == "OpenCode · Orca · Fixture A")
        try f.create(f.orca, """
            INSERT INTO agent_session_records VALUES ('two','{"provider":"opencode","conversationName":"Home",
                "providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"same"}}]}');
            """)
        inbox.merge(f.scan(5))
        let session = try #require(inbox.ordered.first)
        #expect(session.host == .unknown && session.host.target == .none && session.title == nil)
        #expect(session.displayTitle == "project" && session.displaySubtitle == "OpenCode · 未知应用 · project")
    }
}
