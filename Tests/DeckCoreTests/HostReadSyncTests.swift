import Foundation
import Testing
@testable import DeckCore

private let now = Date(timeIntervalSince1970: 1_797_837_649)
private let key = Session.key(tool: .codex, nativeID: "task")

private func time(_ offset: TimeInterval) -> Date { now.addingTimeInterval(offset) }

private extension SQLiteFixture {
    var readProfile: URL { orca.deletingLastPathComponent().appendingPathComponent("profiles/local-default/profile-state.db") }

    func createReadT3() throws {
        try createT3("""
            INSERT INTO orchestration_v2_projection_threads VALUES ('thread', 'Task', 'p', NULL, NULL, '{}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('p', 'thread', 'codex', '{"nativeThreadRef":{"nativeId":"task"}}');
            """)
    }

    func visitT3(at offset: TimeInterval) throws {
        try create(t3, "UPDATE orchestration_v2_projection_threads SET payload_json = '{\"lastVisitedAt\":\"\(time(offset).formatted(.iso8601))\"}'")
    }

    func createReadProfile(_ payload: String) throws {
        try create(readProfile, """
            CREATE TABLE profile_state_documents(domain TEXT PRIMARY KEY, payload TEXT);
            INSERT INTO profile_state_documents VALUES ('ui', '\(payload)');
            """)
    }

    func readScan(at offset: TimeInterval, busy: Bool?, activity: TimeInterval, startedAt: TimeInterval? = nil) -> AgentScan {
        let item = SessionObservation(id: "task", cwd: "/work", title: "Task", busy: busy, activeAt: time(activity),
                                      host: .t3, resultPreview: busy == false ? "Result" : nil, turnStartedAt: startedAt.map(time))
        return AgentScan(now: time(offset), windows: [], hosts: HostIndex.load(home: home),
                         batches: [.codex: SessionBatch(sessions: [item])], liveHosts: [:])
    }
}

private func stop() -> HookEnvelope {
    HookEnvelope(tool: .codex, event: "Stop", wait: false, payload: .object(["session_id": .string("task")]))
}

@Test func t3ReadAtParsesISO8601AndToleratesMissingOrInvalidPayloads() throws {
    try withSQLiteFixture { f in
        try f.createReadT3()
        let cases: [(String, Date?)] = [
            (#"{"lastVisitedAt":"2026-12-21T07:20:49.125Z"}"#, time(0.125)),
            (#"{"lastVisitedAt":"2026-12-21T07:20:49Z"}"#, now),
            (#"{"lastVisitedAt":"not-a-date"}"#, nil),
            (#"{"lastVisitedAt":1797837649}"#, nil),
            (#"{"lastVisitedAt":{"stamp":"2026-12-21T07:20:49Z"}}"#, nil),
            ("{broken", nil),
            ("{}", nil),
        ]
        for (payload, expected) in cases {
            try f.create(f.t3, "UPDATE orchestration_v2_projection_threads SET payload_json = '\(payload)'")
            let hosts = HostIndex.load(home: f.home)
            #expect(hosts.host(for: .codex, id: "task") == .t3)
            #expect(hosts.readAt(for: .codex, id: "task", host: .t3) == expected, "\(payload)")
            #expect(hosts.readAt(for: .codex, id: "task", host: .orca) == nil)
            #expect(hosts.readAt(for: .claude, id: "task", host: .t3) == nil)
        }
        try f.create(f.t3, "ALTER TABLE orchestration_v2_projection_threads DROP COLUMN payload_json")
        let legacy = HostIndex.load(home: f.home)
        #expect(legacy.host(for: .codex, id: "task") == .t3)
        #expect(legacy.title(for: .codex, id: "task") == "Task")
        #expect(legacy.readAt(for: .codex, id: "task", host: .t3) == nil)
    }
}

@Test func t3ReadAtRejectsCompetingThreadsClaimingTheSameHandle() throws {
    try withSQLiteFixture { f in
        try f.createReadT3()
        try f.visitT3(at: 1)
        try f.create(f.t3, """
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('other', 'Other', 'q', NULL, NULL, '{"lastVisitedAt":"2026-12-21T07:20:51Z"}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('q', 'other', 'codex', '{"nativeThreadRef":{"nativeId":"task"}}');
            """)
        let hosts = HostIndex.load(home: f.home)
        #expect(hosts.host(for: .codex, id: "task") == .unknown)
        #expect(hosts.readAt(for: .codex, id: "task", host: .t3) == nil)
        #expect(hosts.readAt(for: .codex, id: "task", host: .unknown) == nil)
    }
}

@Test func orcaReadAtUsesLatestPaneAckButAnyNewerManualUnreadVetoesTheChat() throws {
    try withSQLiteFixture { f in
        try f.createOrca("""
            ('single', '{"provider":"codex","providerHandleChain":[{"handle":{"agent":"codex","nativeId":"one"}}]}'),
            ('multi:chat', '{"provider":"codex","providerHandleChain":[{"handle":{"agent":"codex","nativeId":"many"}}]}'),
            ('blocked', '{"provider":"codex","providerHandleChain":[{"handle":{"agent":"codex","nativeId":"blocked"}}]}'),
            ('ignored', '{"provider":"codex","providerHandleChain":[{"handle":{"agent":"codex","nativeId":"ignored"}}]}')
            """)
        try f.createReadProfile("""
            {"acknowledgedAgentsByPaneKey": {
                "structured-agent-session-single:a": 1500.75,
                "structured-agent-session-multi:chat:a": 2000,
                "structured-agent-session-multi:chat:b": 2500,
                "structured-agent-session-blocked:a": 5000,
                "structured-agent-session-blocked:b": 4000,
                "terminal-ignored:a": 8000,
                "structured-agent-session-ignored": 8500,
                "structured-agent-session-ignored:": 8600,
                "structured-agent-session-ignored:a": "9000",
                "structured-agent-session-ignored:b": true,
                "structured-agent-session-ignored:c": -1
            }, "activityClearedAtByPaneKey": {
                "structured-agent-session-multi:chat:a": 3000,
                "structured-agent-session-multi:chat:c": 3500,
                "structured-agent-session-ignored:d": 0
            }, "manuallyUnreadTurnsByPaneKey": {
                "structured-agent-session-multi:chat:a": 3000,
                "structured-agent-session-blocked:b": 4000.5
            }}
            """)
        let hosts = HostIndex.load(home: f.home)
        #expect(hosts.readAt(for: .codex, id: "one", host: .orca) == Date(timeIntervalSince1970: 1.5))
        #expect(hosts.readAt(for: .codex, id: "many", host: .orca) == Date(timeIntervalSince1970: 3.5))
        #expect(hosts.readAt(for: .codex, id: "blocked", host: .orca) == nil)
        #expect(hosts.readAt(for: .codex, id: "ignored", host: .orca) == nil)

        try f.create(f.readProfile, """
            UPDATE profile_state_documents
            SET payload = json_set(payload, '$.activityClearedAtByPaneKey."structured-agent-session-blocked:b"', 4000.5)
            """)
        #expect(HostIndex.load(home: f.home).readAt(for: .codex, id: "blocked", host: .orca) == Date(timeIntervalSince1970: 5))
        try f.create(f.readProfile, """
            UPDATE profile_state_documents
            SET payload = json_set(payload, '$.manuallyUnreadTurnsByPaneKey."structured-agent-session-blocked:c"', 2000)
            """)
        #expect(HostIndex.load(home: f.home).readAt(for: .codex, id: "blocked", host: .orca) == nil)
    }
}

@Test func orcaReadAtDegradesWithoutAReadableUIDocument() throws {
    try withSQLiteFixture { f in
        try f.createOrca("""
            ('chat', '{"provider":"codex","conversationName":"Task",
                "providerHandleChain":[{"handle":{"agent":"codex","nativeId":"task"}}]}')
            """)
        func readAt() -> Date? {
            let hosts = HostIndex.load(home: f.home)
            #expect(hosts.host(for: .codex, id: "task") == .orca)
            #expect(hosts.title(for: .codex, id: "task") == "Task")
            return hosts.readAt(for: .codex, id: "task", host: .orca)
        }
        #expect(readAt() == nil)
        #expect(!FileManager.default.fileExists(atPath: f.readProfile.path))
        try f.createReadProfile(#"{"activityClearedAtByPaneKey":{"structured-agent-session-chat:pane":2000}}"#)
        #expect(readAt() == Date(timeIntervalSince1970: 2))
        try f.create(f.readProfile, "BEGIN EXCLUSIVE") { #expect(readAt() == nil) }
        #expect(readAt() == Date(timeIntervalSince1970: 2))
        try f.create(f.readProfile, "UPDATE profile_state_documents SET domain = 'other'")
        #expect(readAt() == nil)
    }
}

@Test func inboxClearsHostReadCompletionWithoutNewAgentActivityAndNeverReopensIt() throws {
    try withSQLiteFixture { f in
        try f.createReadT3()
        var inbox = Inbox()
        inbox.merge(f.readScan(at: 0, busy: true, activity: 0))
        #expect(inbox.merge(f.readScan(at: 2, busy: false, activity: 1)).completed.map(\.id) == [key])
        #expect(inbox.visibleSessions(in: .doneUnread).map(\.id) == [key])

        try f.visitT3(at: 3)
        #expect(inbox.merge(f.readScan(at: 4, busy: false, activity: 1)).completed.isEmpty)
        #expect(inbox.visibleSessions(in: .idle).map(\.id) == [key])
        #expect(inbox.sessions[key]?.lastMessage == "Result" && inbox.sessions[key]?.stateObservedAt == time(1))

        try f.visitT3(at: 0)
        inbox.merge(f.readScan(at: 5, busy: false, activity: 1))
        #expect(inbox.visibleSessions(in: .idle).map(\.id) == [key])
    }
}

@Test func inboxSuppressesAnAlreadyReadCompletionAndItsLateStopHook() throws {
    try withSQLiteFixture { f in
        try f.createReadT3()
        var inbox = Inbox()
        inbox.merge(f.readScan(at: 0, busy: true, activity: 0))

        try f.visitT3(at: 1)
        #expect(inbox.merge(f.readScan(at: 2, busy: false, activity: 1)).completed.isEmpty)
        #expect(inbox.visibleSessions(in: .idle).map(\.id) == [key])
        #expect(inbox.apply(stop(), host: .t3, at: time(3)).completed.isEmpty)
        #expect(inbox.visibleSessions(in: .doneUnread).isEmpty)
    }
}

@Test func inboxKeepsANewerTurnUnreadAndHonorsUndoWhenTheHostVisitPredatesIt() throws {
    try withSQLiteFixture { f in
        try f.createReadT3()
        var inbox = Inbox()
        inbox.merge(f.readScan(at: 0, busy: true, activity: 0))
        try f.visitT3(at: 2)
        #expect(inbox.merge(f.readScan(at: 3, busy: false, activity: 1)).completed.isEmpty)

        let next = inbox.merge(f.readScan(at: 6, busy: false, activity: 5, startedAt: 4))
        #expect(next.completed.map(\.id) == [key])
        #expect(inbox.visibleSessions(in: .doneUnread).map(\.id) == [key])
        inbox.markRead(key)
        #expect(inbox.visibleSessions(in: .idle).map(\.id) == [key])
        let restored = inbox.restoreUnread(key, observedAt: next.completed.first?.stateObservedAt)
        #expect(restored)
        #expect(inbox.merge(f.readScan(at: 7, busy: false, activity: 5, startedAt: 4)).completed.isEmpty)
        #expect(inbox.visibleSessions(in: .doneUnread).map(\.id) == [key])
    }
}

@Test func inboxClearsAStopCompletionOnlyWhenTheVisitCoversItsLatestConfirmation() throws {
    try withSQLiteFixture { f in
        try f.createReadT3()
        var inbox = Inbox()
        inbox.merge(f.readScan(at: 0, busy: true, activity: 0))
        #expect(inbox.apply(stop(), host: .t3, at: time(2)).completed.map(\.id) == [key])

        try f.visitT3(at: 2)
        #expect(inbox.merge(f.readScan(at: 4, busy: false, activity: 3)).completed.isEmpty)
        #expect(inbox.visibleSessions(in: .doneUnread).map(\.id) == [key])
        #expect(inbox.sessions[key]?.stateObservedAt == time(2))

        try f.visitT3(at: 3)
        #expect(inbox.merge(f.readScan(at: 5, busy: nil, activity: 3)).completed.isEmpty)
        #expect(inbox.visibleSessions(in: .idle).map(\.id) == [key])
    }
}

@Test func inboxDoesNotClearUnreadWhenHostsDisagreeOnOwnership() throws {
    try withSQLiteFixture { f in
        try f.createReadT3()
        var inbox = Inbox()
        inbox.merge(f.readScan(at: 0, busy: true, activity: 0))
        #expect(inbox.merge(f.readScan(at: 2, busy: false, activity: 1)).completed.map(\.id) == [key])

        try f.visitT3(at: 3)
        try f.createOrca("""
            ('chat', '{"provider":"codex","providerHandleChain":[{"handle":{"agent":"codex","nativeId":"task"}}]}')
            """)
        #expect(inbox.merge(f.readScan(at: 4, busy: false, activity: 1)).completed.isEmpty)
        #expect(inbox.sessions[key]?.host == .unknown)
        #expect(inbox.visibleSessions(in: .doneUnread).map(\.id) == [key])
    }
}
