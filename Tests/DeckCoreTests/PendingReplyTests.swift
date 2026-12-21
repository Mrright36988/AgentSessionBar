import Foundation
import Testing
@testable import DeckCore

private let requestTime = Date(timeIntervalSince1970: 1_797_837_649.125)
private let codexKey = Session.key(tool: .codex, nativeID: "same")

private func time(_ seconds: TimeInterval) -> Date { requestTime.addingTimeInterval(seconds) }

private extension SQLiteFixture {
    func createPendingT3(_ rows: String = "") throws {
        // Deliberately omit runtime payloads: only the matching turn item can supply a question.
        try createT3("""
            CREATE TABLE orchestration_v2_projection_provider_turns(
                provider_turn_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT);
            CREATE TABLE orchestration_v2_projection_runtime_requests(
                runtime_request_id TEXT PRIMARY KEY, thread_id TEXT, provider_turn_id TEXT,
                kind TEXT, status TEXT, created_at TEXT, resolved_at TEXT);
            CREATE INDEX pending ON orchestration_v2_projection_runtime_requests(thread_id) WHERE status = 'pending';
            INSERT INTO orchestration_v2_projection_threads VALUES ('thread', 'Task', 'p', NULL, NULL, '{}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('p', 'thread', 'codex', '{"nativeThreadRef":{"nativeId":"same"}}');
            INSERT INTO orchestration_v2_projection_provider_turns VALUES ('turn', 'thread', 'p');
            INSERT INTO orchestration_v2_projection_runtime_requests VALUES
                ('one', 'thread', 'turn', 'user_input', 'pending', '2026-12-21T07:20:49.125Z', NULL);
            \(rows)
            """)
    }
}

private let itemsTable = """
    CREATE TABLE orchestration_v2_projection_turn_items(
        thread_id TEXT, provider_turn_id TEXT, type TEXT, status TEXT, payload_json TEXT);
    CREATE INDEX items ON orchestration_v2_projection_turn_items(thread_id, type, status);
    """

private func observation(_ host: AgentHost, busy: Bool? = true, at offset: TimeInterval = -1,
                         preview: String? = nil, startedAt: TimeInterval? = nil) -> SessionObservation {
    SessionObservation(id: "same", cwd: "/work", title: "Task", busy: busy, activeAt: time(offset),
                       host: host, resultPreview: preview, turnStartedAt: startedAt.map(time))
}

private func scan(_ hosts: HostIndex, at offset: TimeInterval,
                  batch: SessionBatch = SessionBatch(sessions: [observation(.t3)])) -> AgentScan {
    AgentScan(now: time(offset), windows: [], hosts: hosts, batches: [.codex: batch], liveHosts: [:])
}

private func hook(_ event: String, tool: Tool = .codex, message: String? = nil) -> HookEnvelope {
    var payload: [String: JSONValue] = ["session_id": .string("same"), "cwd": .string("/work"), "tool_name": .string("Bash")]
    if let message { payload["last_assistant_message"] = .string(message) }
    return HookEnvelope(tool: tool, event: event, wait: event == "PermissionRequest", payload: .object(payload))
}

@Test func pendingReplyMatchesTheExactProviderTurnAndWaitingRequest() throws {
    try withSQLiteFixture { f in
        try f.createPendingT3("""
            INSERT INTO orchestration_v2_projection_provider_turns VALUES ('foreign', 'other', 'p');
            INSERT INTO orchestration_v2_projection_runtime_requests VALUES
                ('wrong-thread', 'other', 'turn', 'user_input', 'pending', '2026-12-21T07:00:00Z', NULL),
                ('wrong-provider', 'other', 'foreign', 'user_input', 'pending', '2026-12-21T07:00:00Z', NULL),
                ('approval', 'thread', 'turn', 'approval', 'pending', '2026-12-21T07:00:00Z', NULL),
                ('answered', 'thread', 'turn', 'user_input', 'pending', '2026-12-21T07:00:00Z', 'past');
            \(itemsTable)
            INSERT INTO orchestration_v2_projection_turn_items VALUES
                ('other', 'turn', 'user_input_request', 'waiting', '{"requestId":"one"}'),
                ('thread', 'other', 'user_input_request', 'waiting', '{"requestId":"one"}'),
                ('thread', 'turn', 'other', 'waiting', '{"requestId":"one"}'),
                ('thread', 'turn', 'user_input_request', 'completed', '{"requestId":"one"}'),
                ('thread', 'turn', 'user_input_request', 'waiting', '{"requestId":"other"}'),
                ('thread', 'turn', 'user_input_request', 'waiting',
                 '{"requestId":"one","responseMode":"message","questions":[{"question":"  A\\n or B? "},{"question":"Next?"}]}');
            """)
        let hosts = HostIndex.load(home: f.home)
        let expected = PendingReplyInfo(id: "one", question: "A or B?", createdAt: requestTime)
        #expect(hosts.pendingReply(for: .codex, id: "same", host: .t3) == expected)
        #expect(hosts.pendingReply(for: .claude, id: "same", host: .t3) == nil)
        #expect(hosts.pendingReply(for: .codex, id: "different", host: .t3) == nil)
        #expect(hosts.pendingReply(for: .codex, id: "same", host: .orca) == nil)
        try f.create(f.t3, "UPDATE orchestration_v2_projection_provider_threads SET driver = 'claudeAgent'")
        #expect(HostIndex.load(home: f.home).pendingReply(for: .claude, id: "same", host: .t3) == expected)
    }
}

@Test func pendingReplyNeedsNoPreviewAndBoundsTheFirstQuestion() throws {
    try withSQLiteFixture { f in
        try f.createPendingT3()
        func reply() -> PendingReplyInfo? { HostIndex.load(home: f.home).pendingReply(for: .codex, id: "same", host: .t3) }
        let generic = PendingReplyInfo(id: "one", question: nil, createdAt: requestTime)
        #expect(reply() == generic)
        try f.create(f.t3, """
            \(itemsTable)
            INSERT INTO orchestration_v2_projection_turn_items VALUES
                ('thread', 'turn', 'user_input_request', 'waiting', '{broken'),
                ('thread', 'turn', 'user_input_request', 'waiting', '{"requestId":"one","questions":[{"question":{}}]}');
            """)
        #expect(reply() == generic)
        let long = String(repeating: "问", count: 180)
        try f.create(f.t3, """
            UPDATE orchestration_v2_projection_turn_items SET payload_json = '{"requestId":"one","questions":[{"question":"\(long)"}]}';
            """)
        #expect(reply()?.question == String(long.prefix(120)))
    }
}

@Test func pendingReplyAdvancesOnResolutionAndIgnoresCancelledOrOlderSnapshots() throws {
    try withSQLiteFixture { f in
        try f.createPendingT3("""
            INSERT INTO orchestration_v2_projection_runtime_requests VALUES
                ('earlier', 'thread', 'turn', 'user_input', 'pending', '2026-12-21T07:20:40Z', NULL);
            """)
        var inbox = Inbox()
        let initial = scan(HostIndex.load(home: f.home), at: 1)
        inbox.merge(initial)
        #expect(inbox.pendingSessions.map(\.pendingReply?.id) == ["earlier"])
        #expect(inbox.attentionCount == 1 && inbox.waitingCount == 0 && inbox.cards.isEmpty)
        try f.create(f.t3, "UPDATE orchestration_v2_projection_runtime_requests SET status='resolved' WHERE runtime_request_id='earlier'")
        let next = scan(HostIndex.load(home: f.home), at: 5)
        inbox.merge(next)
        inbox.merge(initial)
        #expect(inbox.pendingSessions.map(\.pendingReply?.id) == ["one"])
        try f.create(f.t3, "UPDATE orchestration_v2_projection_runtime_requests SET status='cancelled' WHERE runtime_request_id='one'")
        inbox.merge(scan(HostIndex.load(home: f.home), at: 10))
        inbox.merge(next)
        #expect(inbox.attentionCount == 0 && inbox.pendingSessions.isEmpty)
        #expect(inbox.visibleSessions(in: .running).map(\.id) == [codexKey])
        #expect(inbox.sessions[codexKey]?.updatedAt == time(-1))
    }
}

@Test func pendingReplyRequiresCurrentUnambiguousOwnershipAndAnObservedSession() throws {
    try withSQLiteFixture { f in
        try f.createPendingT3()
        let hosts = HostIndex.load(home: f.home)
        var inbox = Inbox()
        inbox.merge(scan(hosts, at: 1))
        #expect(inbox.attentionCount == 1)
        inbox.apply(hook("SessionStart"), host: .orca, at: time(3))
        inbox.merge(scan(hosts, at: 2))
        #expect(inbox.sessions[codexKey]?.host == .orca && inbox.attentionCount == 0)
        inbox.merge(scan(hosts, at: 4))
        inbox.merge(scan(hosts, at: 5, batch: SessionBatch()))
        #expect(inbox.sessions.count == 1 && inbox.attentionCount == 0)
        inbox.merge(scan(hosts, at: 6))
        inbox.merge(scan(HostIndex(), at: 7))
        #expect(inbox.attentionCount == 0)
        inbox.merge(scan(hosts, at: 8))
        inbox.merge(scan(hosts, at: 9, batch: SessionBatch(retired: ["same"])))
        inbox.merge(scan(hosts, at: 8))
        #expect(inbox.sessions.isEmpty && inbox.attentionCount == 0)

        try f.createOrca("""
            ('other', '{"provider":"codex","providerHandleChain":[{"handle":{"agent":"codex","nativeId":"same"}}]}')
            """)
        let conflict = HostIndex.load(home: f.home)
        #expect(conflict.host(for: .codex, id: "same") == .unknown)
        for host in [AgentHost.t3, .unknown, .orca] {
            inbox.merge(scan(conflict, at: 10, batch: SessionBatch(sessions: [observation(host)])))
            #expect(inbox.pendingSessions.isEmpty)
        }
    }
}

@Test func pendingReplyDoesNotFollowAnInactiveProviderWithTheSameNativeID() throws {
    try withSQLiteFixture { f in
        try f.createPendingT3()
        var inbox = Inbox()
        inbox.merge(scan(HostIndex.load(home: f.home), at: 1))
        #expect(inbox.attentionCount == 1)
        try f.create(f.t3, """
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('new', 'thread', 'codex', '{"nativeThreadRef":{"nativeId":"same"}}');
            UPDATE orchestration_v2_projection_threads SET active_provider_thread_id = 'new';
            """)
        inbox.merge(scan(HostIndex.load(home: f.home), at: 2))
        #expect(inbox.sessions[codexKey]?.host == .t3 && inbox.attentionCount == 0)
        try f.create(f.t3, "UPDATE orchestration_v2_projection_threads SET active_provider_thread_id = NULL")
        inbox.merge(scan(HostIndex.load(home: f.home), at: 3))
        #expect(inbox.attentionCount == 0)
        try f.create(f.t3, "UPDATE orchestration_v2_projection_threads SET active_provider_thread_id = 'p', archived_at = 'past'")
        inbox.merge(scan(HostIndex.load(home: f.home), at: 4))
        #expect(inbox.sessions.isEmpty && inbox.attentionCount == 0)
    }
}

@Test func conflictingT3ThreadsCannotMixOneThreadsQuestionWithAnothersTitle() throws {
    try withSQLiteFixture { f in
        try f.createPendingT3("""
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('other', 'Other task', 'q', 'past', NULL, '{}'), ('old', 'Deleted', 'r', NULL, 'past', '{}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('q', 'other', 'codex', '{"nativeThreadRef":{"nativeId":"same"}}'),
                ('r', 'old', 'codex', '{"nativeThreadRef":{"nativeId":"same"}}');
            """)
        var inbox = Inbox()
        inbox.merge(scan(HostIndex.load(home: f.home), at: 1))
        #expect(inbox.pendingSessions.map(\.pendingReply?.id) == ["one"])
        try f.create(f.t3, "UPDATE orchestration_v2_projection_threads SET archived_at = NULL WHERE thread_id = 'other'")
        let conflict = HostIndex.load(home: f.home)
        #expect(conflict.host(for: .codex, id: "same") == .unknown)
        #expect(conflict.title(for: .codex, id: "same") == nil)
        #expect(conflict.pendingReply(for: .codex, id: "same", host: .t3) == nil)
        inbox.merge(scan(conflict, at: 2))
        let session = try #require(inbox.sessions[codexKey])
        #expect(session.host == .unknown && session.title == nil && !session.canQueue)
        #expect(inbox.pendingSessions.isEmpty)
        try f.create(f.t3, "UPDATE orchestration_v2_projection_threads SET archived_at = 'past' WHERE thread_id = 'other'")
        let restored = HostIndex.load(home: f.home)
        #expect(restored.title(for: .codex, id: "same") == "Task")
        inbox.merge(scan(restored, at: 3))
        #expect(inbox.pendingSessions.map(\.pendingReply?.id) == ["one"])
    }
}

@Test func pendingReplyPartitionsAppsWithoutStealingBlockingCardsOrUnreadResults() throws {
    try withSQLiteFixture { f in
        try f.createPendingT3()
        let cursor = IDEWindow(pid: 1, workspaceFolders: ["/work"], ideName: "Cursor")
        func snapshot(_ offset: TimeInterval) -> AgentScan {
            AgentScan(now: time(offset), windows: [cursor], hosts: HostIndex.load(home: f.home), batches: [
                .codex: SessionBatch(sessions: [observation(.t3)]),
                .claude: SessionBatch(sessions: [observation(.cursor)]),
                .opencode: SessionBatch(sessions: [observation(.orca, at: -2)]),
                .deepseek: SessionBatch(sessions: [observation(.deepseek, at: -3)]),
            ], liveHosts: [.claude: .cursor])
        }
        var inbox = Inbox()
        let request = hook("PermissionRequest", tool: .claude)
        let held = try #require(inbox.apply(request, sessionKey: request.sessionKey, host: .cursor, at: time(0)).opened)
        #expect(inbox.merge(snapshot(1)) == Inbox.Change())
        let pending = try #require(inbox.pendingSessions.first)
        #expect(pending.id == codexKey && pending.running && inbox.state(of: pending) == .running)
        #expect(!pending.canQueue && !pending.canAnswerHooks)
        #expect(inbox.visibleSessions(in: .running).map(\.tool) == [.opencode, .deepseek])
        #expect(inbox.visibleSessions(in: .waiting).map(\.tool) == [.claude])
        #expect(inbox.waitingCount == 1 && inbox.attentionCount == 2)

        for offset in [2.0, 3.0] {
            let info = try #require(inbox.apply(hook("PermissionRequest"), host: .t3, at: time(offset)).opened)
            #expect(!info.holdsReply)
        }
        #expect(inbox.pendingSessions.isEmpty && inbox.waitingCount == 2 && inbox.attentionCount == 2)
        #expect(inbox.visibleSessions(in: .waiting).map(\.tool) == [.codex, .claude])
        inbox.apply(hook("Stop", message: "Finished"), host: .t3, at: time(4))
        #expect(inbox.pendingSessions.first?.unread == true && inbox.visibleSessions(in: .doneUnread).isEmpty)
        try f.create(f.t3, "UPDATE orchestration_v2_projection_runtime_requests SET status='resolved', resolved_at='now'")
        #expect(inbox.merge(snapshot(5)) == Inbox.Change())
        #expect(inbox.visibleSessions(in: .doneUnread).map(\.lastMessage) == ["Finished"])
        #expect(inbox.cards[held.id]?.holdsReply == true && inbox.attentionCount == 1)
    }
}

@Test func inboxRestoresOnlyTheReadCompletionStillOnScreen() throws {
    var inbox = Inbox()
    func restore(_ at: Date?) -> Bool { inbox.restoreUnread(codexKey, observedAt: at) }
    let stop = hook("Stop")
    inbox.apply(stop, sessionKey: codexKey, host: .t3, at: time(0))
    let completed = try #require(inbox.sessions[codexKey]?.stateObservedAt)
    #expect(!restore(completed))
    inbox.markRead(codexKey)
    #expect(!restore(nil))
    #expect(restore(completed))
    #expect(inbox.visibleSessions(in: .doneUnread).map(\.id) == [codexKey])
    inbox.markRead(codexKey)
    inbox.apply(hook("UserPromptSubmit"), at: time(1))
    #expect(!restore(completed))
    inbox.apply(stop, at: time(2))
    inbox.markRead(codexKey)
    #expect(!restore(completed))
    #expect(inbox.sessions[codexKey]?.unread == false)
    _ = inbox.removeSession(codexKey)
    #expect(!restore(time(2)))
    inbox.merge(scan(HostIndex(), at: 3, batch: SessionBatch(sessions: [observation(.t3, busy: false, at: 2)])))
    #expect(!restore(time(2)))
    inbox.discovered(id: codexKey, tool: .codex, cwd: "/work", title: nil, busy: true, activeAt: time(4), at: time(4))
    inbox.discovered(id: codexKey, tool: .codex, cwd: "/work", title: nil, busy: false, activeAt: time(5), at: time(5))
    inbox.markRead(codexKey)
    #expect(restore(time(5)))
}

@Test func scanAndStopKeepTheFirstTokenAndOnlyFillProvenMissingText() throws {
    func snapshot(_ at: TimeInterval, _ item: SessionObservation) -> AgentScan {
        scan(HostIndex(), at: at, batch: SessionBatch(sessions: [item]))
    }
    let start = snapshot(0, observation(.t3, startedAt: -1))
    let end = snapshot(5, observation(.t3, busy: false, at: 3, preview: "Preview", startedAt: -1))
    for stopFirst in [true, false] {
        var inbox = Inbox()
        inbox.merge(start)
        let first = stopFirst ? inbox.apply(hook("Stop"), at: time(1)) : inbox.merge(end)
        let token = try #require(first.completed.first?.stateObservedAt)
        inbox.markRead(codexKey)
        if stopFirst {
            let unrelated = observation(.t3, busy: false, at: 2, preview: "Wrong", startedAt: -9)
            #expect(inbox.merge(snapshot(2, unrelated)).completed.isEmpty)
            #expect(inbox.sessions[codexKey]?.lastMessage == nil)
            #expect(inbox.merge(end).completed.isEmpty)
            #expect(inbox.sessions[codexKey]?.lastMessage == "Preview")
        }
        #expect(inbox.apply(hook("Stop", message: "Full result"), at: time(6)).completed.isEmpty)
        #expect(inbox.apply(hook("Stop", message: "  "), at: time(7)).completed.isEmpty)
        // A stale busy timestamp newer than the frozen token cannot restart this completed turn.
        inbox.merge(snapshot(8, observation(.t3, at: 4)))
        let duplicate = observation(.t3, busy: false, at: 9, preview: "Duplicate", startedAt: -1)
        #expect(inbox.merge(snapshot(9, duplicate)).completed.isEmpty)
        let session = try #require(inbox.sessions[codexKey])
        #expect(session.stateObservedAt == token && !session.unread && !session.running)
        #expect(session.lastMessage == "Full result")
        let restored = inbox.restoreUnread(codexKey, observedAt: token)
        #expect(restored)
    }
}

@Test func onlyANewerTerminalScanClosesInformationalCardsAndNeverAConnectedApproval() throws {
    let cursor = IDEWindow(pid: 1, workspaceFolders: ["/work"], ideName: "Cursor")
    func snapshot(_ offset: TimeInterval, _ active: TimeInterval, busy: Bool? = false) -> AgentScan {
        let batch = SessionBatch(sessions: [observation(.cursor, busy: busy, at: active, preview: "Done")])
        return AgentScan(now: time(offset), windows: [cursor], hosts: HostIndex(),
                         batches: [.codex: batch, .claude: batch], liveHosts: [.claude: .cursor])
    }
    var inbox = Inbox()
    let request = hook("PermissionRequest"), approval = hook("PermissionRequest", tool: .claude)
    let info = try #require(inbox.apply(request, sessionKey: request.sessionKey, host: .cursor, at: time(1)).opened)
    let held = try #require(inbox.apply(approval, sessionKey: approval.sessionKey, host: .cursor, at: time(1)).opened)
    #expect(!info.holdsReply && held.holdsReply)
    for stale in [snapshot(0, 0), snapshot(2, 1), snapshot(3, 3, busy: nil)] {
        #expect(inbox.merge(stale) == Inbox.Change())
        #expect(inbox.waitingCount == 2)
    }
    let end = snapshot(5, 4)
    let change = inbox.merge(end)
    #expect(change.closed == [info.id] && change.completed.map(\.id) == [codexKey])
    #expect(inbox.visibleSessions(in: .doneUnread).map(\.lastMessage) == ["Done"])
    #expect(inbox.waitingCount == 1 && inbox.cards[held.id] == held)
    #expect(inbox.merge(end) == Inbox.Change())
    #expect(inbox.apply(hook("Stop"), at: time(6)).completed.isEmpty)
}

@Test func inboxTakesAResultPreviewOnlyOnANewCompletionAndPrefersTheHook() {
    func snapshot(_ offset: TimeInterval, _ busy: Bool?, _ preview: String?, activeAt: TimeInterval? = nil) -> AgentScan {
        let item = observation(.orca, busy: busy, at: activeAt ?? offset, preview: preview)
        return scan(HostIndex(), at: offset, batch: SessionBatch(sessions: [item]))
    }
    var inbox = Inbox()
    inbox.merge(snapshot(0, false, "Already finished"))
    #expect(inbox.sessions[codexKey]?.lastMessage == nil)
    inbox.merge(snapshot(1, true, nil))
    inbox.merge(snapshot(2, false, "Stale", activeAt: 0))
    inbox.merge(snapshot(3, nil, "Metadata"))
    #expect(inbox.sessions[codexKey]?.running == true && inbox.sessions[codexKey]?.lastMessage == nil)
    let done = inbox.merge(snapshot(4, false, "This turn"))
    #expect(done.completed.map(\.lastMessage) == ["This turn"])
    inbox.markRead(codexKey)
    let restored = inbox.restoreUnread(codexKey, observedAt: time(4))
    #expect(restored)
    inbox.apply(hook("Stop", message: "Hook"), at: time(5))
    #expect(inbox.merge(snapshot(6, false, "Duplicate")).completed.isEmpty)
    #expect(inbox.sessions[codexKey]?.lastMessage == "Hook")
    inbox.merge(snapshot(7, true, "Old result"))
    #expect(inbox.sessions[codexKey]?.lastMessage == nil)
    inbox.merge(snapshot(8, false, nil))
    #expect(inbox.sessions[codexKey]?.lastMessage == nil)
}
