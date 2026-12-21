import DeckCore
import Foundation
import Testing

private struct FixtureSource: AgentSource {
    let tool: Tool
    let host: AgentHost
    var present = true
    var busy: Bool? = true
    var ids = ["same"]

    func sessions(in context: AgentContext) -> [SessionObservation] {
        guard present else { return [] }
        return ids.map { SessionObservation(id: $0, cwd: "/work", title: "Task", busy: busy,
                                            activeAt: context.now, host: host) }
    }

    func usage(in context: AgentContext) -> DailyTokens? { nil }
}

private let cursor = IDEWindow(pid: 1, workspaceFolders: ["/work"], ideName: "Cursor")

private func hook(_ tool: Tool, _ event: String) -> HookEnvelope {
    HookEnvelope(tool: tool, event: event, wait: event == "PermissionRequest",
                 payload: .object(["session_id": .string("same"), "cwd": .string("/work")]))
}

@Test func aNativeIDCollisionCannotSettleAnotherAgentsApprovalOrMoveItsSession() throws {
    let now = Date()
    let registry = AgentRegistry([FixtureSource(tool: .codex, host: .t3), FixtureSource(tool: .claude, host: .cursor),
                                  FixtureSource(tool: .opencode, host: .orca), FixtureSource(tool: .deepseek, host: .deepseek)])
    let scan = registry.sessions(in: AgentContext(now: now, windows: [cursor]))
    var inbox = Inbox()
    let approval = hook(.claude, "PermissionRequest")
    let card = try #require(inbox.apply(approval, sessionKey: approval.sessionKey, host: .cursor, at: now).opened)
    #expect(inbox.merge(scan).closed.isEmpty)
    #expect(inbox.sessions.count == 4)
    #expect(inbox.sessions.values.allSatisfy { $0.nativeID == "same" })
    let stop = hook(.codex, "Stop")
    #expect(inbox.apply(stop, sessionKey: stop.sessionKey, host: .t3, at: now.addingTimeInterval(1)).closed.isEmpty)
    #expect(inbox.merge(scan).closed.isEmpty)
    let claude = try #require(inbox.sessions[card.sessionId])
    let codex = try #require(inbox.sessions[Session.key(tool: .codex, nativeID: "same")])
    #expect(inbox.state(of: claude) == .waiting)
    #expect(inbox.state(of: codex) == .doneUnread)
    #expect(claude.canAnswerHooks && !codex.canQueue)
    #expect(inbox.waitingCount == 1)
    let end = hook(.codex, "SessionEnd")
    #expect(inbox.apply(end, sessionKey: end.sessionKey, host: .t3, at: now.addingTimeInterval(2)).closed.isEmpty)
    #expect(inbox.sessions.count == 3 && inbox.cards[card.id] != nil)
}

@Test func logsExpireAfterTwoHoursButLiveCursorTabsDisappearWithTheRegistry() throws {
    let now = Date()
    let live = AgentRegistry([FixtureSource(tool: .claude, host: .cursor), FixtureSource(tool: .opencode, host: .t3)],
                             liveHosts: [.claude: .cursor])
    let empty = AgentRegistry([FixtureSource(tool: .claude, host: .cursor, present: false),
                               FixtureSource(tool: .opencode, host: .t3, present: false)], liveHosts: [.claude: .cursor])
    var inbox = Inbox()
    #expect(inbox.merge(live.sessions(in: AgentContext(now: now, windows: [cursor]))).closed.isEmpty)
    let approval = hook(.claude, "PermissionRequest")
    let card = try #require(inbox.apply(approval, sessionKey: approval.sessionKey, host: .cursor, at: now.addingTimeInterval(1)).opened)
    #expect(inbox.merge(empty.sessions(in: AgentContext(now: now))).closed.isEmpty)
    #expect(inbox.merge(empty.sessions(in: AgentContext(now: now.addingTimeInterval(2)))).closed == [card.id])
    #expect(inbox.ordered.map(\.tool) == [.opencode])
    #expect(inbox.merge(empty.sessions(in: AgentContext(now: now.addingTimeInterval(7201)))).closed.isEmpty)
    #expect(inbox.sessions.isEmpty)
}

@Test func onlyTheOriginalHookToolsDecodeAndOnlyVerifiedHostsHaveControls() throws {
    for tool in [Tool.claude, .codex] {
        let wire = try JSONEncoder().encode(hook(tool, "Stop"))
        let data = try #require(try JSONSerialization.jsonObject(with: wire) as? [String: Any])
        #expect(data["tool"] as? String == tool.rawValue)
        #expect(try JSONDecoder().decode(HookEnvelope.self, from: wire).tool == tool)
    }
    for tool in [Tool.opencode, .deepseek, Tool(rawValue: "other")] {
        let event = hook(tool, "PermissionRequest")
        let wire = try JSONEncoder().encode(event)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(HookEnvelope.self, from: wire) }
        var inbox = Inbox()
        #expect(inbox.apply(event, sessionKey: event.sessionKey, host: .cursor, at: Date()).opened == nil)
        #expect(inbox.sessions.isEmpty)
    }
    for host in [AgentHost.t3, .orca, .claude, .codex, .deepseek, .opencode, .unknown] {
        #expect(!Session(id: "s", tool: .codex, cwd: "/", updatedAt: Date(), host: host).canQueue)
        #expect(!Session(id: "s", tool: .claude, cwd: "/", updatedAt: Date(), host: host).canAnswerHooks)
    }
    #expect(Session(id: "s", tool: .codex, cwd: "/", updatedAt: Date(), host: .cursor).canQueue)
}

@Test func aLateHostIndexEvictsDelegatedThreadsWithoutWaitingTwoHours() throws {
    try withSQLiteFixture { f in
        let now = Date()
        let ids = (1...6).map { "child-\($0)" }
        var inbox = Inbox()
        let before = AgentRegistry([FixtureSource(tool: .opencode, host: .unknown, ids: ids)])
        inbox.merge(before.sessions(in: AgentContext(home: f.home, now: now)))
        #expect(inbox.ordered.filter(\.running).count == 6)
        try f.createT3(ids.map { id in
            """
            INSERT INTO orchestration_v2_projection_threads VALUES ('thread:delegated-task:\(id)', 'Task', '\(id)', NULL, NULL, '{}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('\(id)', 'thread:delegated-task:\(id)', 'opencode', '{"nativeThreadRef":{"nativeId":"\(id)"}}');
            """
        }.joined(separator: "\n"))
        let after = AgentRegistry([FixtureSource(tool: .opencode, host: .unknown, present: false)])
        let next = AgentContext(home: f.home, now: now.addingTimeInterval(5), hosts: HostIndex.load(home: f.home))
        #expect(inbox.merge(after.sessions(in: next)).completed.isEmpty)
        #expect(inbox.sessions.isEmpty)
    }
}

@Test func retirementClosesReadOnlyCardsButCannotInterruptANewerHook() throws {
    try withSQLiteFixture { f in
        try f.createT3("""
            INSERT INTO orchestration_v2_projection_threads VALUES ('main','Old','p','past',NULL,'{}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('p','main','codex','{"nativeThreadRef":{"nativeId":"same"}}');
            """)
        let now = Date(), hosts = HostIndex.load(home: f.home)
        let empty = AgentRegistry([FixtureSource(tool: .codex, host: .t3, present: false)])
        func scan(_ offset: TimeInterval) -> AgentScan {
            empty.sessions(in: AgentContext(home: f.home, now: now.addingTimeInterval(offset), hosts: hosts))
        }
        var inbox = Inbox()
        let submit = hook(.codex, "UserPromptSubmit"), request = hook(.codex, "PermissionRequest")
        inbox.apply(submit, sessionKey: submit.sessionKey, host: .t3, at: now)
        inbox.merge(scan(-1))
        #expect(inbox.ordered.first?.running == true)
        let card = try #require(inbox.apply(request, sessionKey: request.sessionKey, host: .t3, at: now).opened)
        #expect(!card.holdsReply)
        #expect(inbox.merge(scan(-1)).closed.isEmpty)
        #expect(inbox.cards[card.id] == card)
        let change = inbox.merge(scan(1))
        #expect(change.closed == [card.id] && change.completed.isEmpty)
        #expect(inbox.sessions.isEmpty && inbox.waitingCount == 0)
    }
}

@Test func expirationReleasesOnlyInformationalCardsWhileAValidHookIsWaiting() throws {
    let now = Date()
    var inbox = Inbox()
    let readOnly = hook(.codex, "PermissionRequest"), waiting = hook(.claude, "PermissionRequest")
    let info = try #require(inbox.apply(readOnly, sessionKey: readOnly.sessionKey, host: .cursor, at: now).opened)
    let held = try #require(inbox.apply(waiting, sessionKey: waiting.sessionKey, host: .cursor, at: now).opened)
    let registry = AgentRegistry([FixtureSource(tool: .claude, host: .cursor, present: false),
                                  FixtureSource(tool: .codex, host: .cursor, present: false)], liveHosts: [.claude: .cursor])
    let scan = registry.sessions(in: AgentContext(now: now.addingTimeInterval(7201), windows: [cursor]))
    #expect(inbox.merge(scan).closed == [info.id])
    #expect(inbox.cards[held.id]?.holdsReply == true)
    #expect(inbox.waitingCount == 1 && inbox.ordered.map(\.tool) == [.claude])
}

@Test func sessionEndBlocksOldScansUntimedRolloutsAndLateHooksOnlyForTheEndedTool() throws {
    let now = Date()
    var inbox = Inbox()
    let registry = AgentRegistry([FixtureSource(tool: .codex, host: .t3), FixtureSource(tool: .opencode, host: .t3)])
    let old = registry.sessions(in: AgentContext(now: now))
    inbox.merge(old)
    let end = hook(.codex, "SessionEnd"), prompt = hook(.codex, "UserPromptSubmit")
    let key = try #require(end.sessionKey)
    inbox.apply(end, sessionKey: key, host: .t3, at: now.addingTimeInterval(1))
    inbox.merge(old)
    inbox.apply(prompt, sessionKey: key, host: .t3, at: now)
    for (busy, at) in [(true as Bool?, now as Date?), (true, nil), (nil, now.addingTimeInterval(2))] {
        inbox.discovered(id: key, tool: .codex, cwd: "/work", title: "Old", busy: busy, activeAt: at,
                         nativeID: "same", host: .t3, at: now.addingTimeInterval(3))
    }
    #expect(inbox.ordered.map(\.tool) == [.opencode])
    inbox.merge(registry.sessions(in: AgentContext(now: now.addingTimeInterval(4))))
    #expect(inbox.sessions[key]?.running == true)
    inbox.apply(end, sessionKey: key, host: .t3, at: now.addingTimeInterval(5))
    inbox.apply(prompt, sessionKey: key, host: .t3, at: now.addingTimeInterval(6))
    #expect(inbox.sessions[key]?.running == true)
    inbox.apply(end, sessionKey: key, host: .t3, at: now.addingTimeInterval(7))
    let later = now.addingTimeInterval(7300)
    inbox.merge(AgentRegistry([]).sessions(in: AgentContext(now: later)))
    inbox.discovered(id: key, tool: .codex, cwd: "/work", title: nil, busy: nil, nativeID: "same", host: .t3, at: later)
    #expect(inbox.sessions[key]?.running == false)
}

@Test func coldClaudeApprovalRequiresLiveCursorEvidenceAndReleasesOnHostSwitch() throws {
    try withSQLiteFixture { f in
        let home = f.home, fm = FileManager.default
        let registry = home.appendingPathComponent(".claude/sessions")
        let locks = home.appendingPathComponent(".claude/ide")
        try fm.createDirectory(at: registry, withIntermediateDirectories: true)
        try fm.createDirectory(at: locks, withIntermediateDirectories: true)
        let live = #"{"pid":\#(getpid()),"sessionId":"same","cwd":"/work","entrypoint":"claude-vscode","status":"busy"}"#
        try Data(live.utf8).write(to: registry.appendingPathComponent("live.json"))
        #expect(!ClaudeRegistry.confirmsCursorHook(id: "same", home: home))
        let lock = locks.appendingPathComponent("fixture.lock")
        try Data(#"{"pid":1,"workspaceFolders":["/other"],"ideName":"Cursor"}"#.utf8).write(to: lock)
        #expect(!ClaudeRegistry.confirmsCursorHook(id: "same", home: home))
        try Data(#"{"pid":1,"workspaceFolders":["/work"],"ideName":"Cursor"}"#.utf8).write(to: lock)
        #expect(ClaudeRegistry.confirmsCursorHook(id: "same", home: home))
        #expect(AgentHost.confirmsCursor(.codex, id: "same", cwd: "/work", windows: [cursor], hosts: HostIndex()))

        let now = Date()
        var inbox = Inbox()
        let request = hook(.claude, "PermissionRequest")
        let card = try #require(inbox.apply(request, sessionKey: request.sessionKey, host: .cursor, at: now).opened)
        let original = AgentRegistry([FixtureSource(tool: .claude, host: .cursor)])
        let snapshot = original.sessions(in: AgentContext(home: home, now: now, windows: [cursor]))
        #expect(inbox.merge(snapshot).closed.isEmpty)
        try f.createT3("""
            INSERT INTO orchestration_v2_projection_threads VALUES ('main','Hosted','p',NULL,NULL,'{}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('p','main','claudeAgent','{"nativeThreadRef":{"nativeId":"same"}}');
            """)
        try f.createOrca("""
            ('other', '{"provider":"codex","providerHandleChain":[{"handle":{"agent":"codex","nativeId":"same"}}]}')
            """)
        #expect(!ClaudeRegistry.confirmsCursorHook(id: "same", home: home))
        let hosts = HostIndex.load(home: home)
        #expect(!AgentHost.confirmsCursor(.codex, id: "same", cwd: "/work", windows: [cursor], hosts: hosts))
        let moved = AgentRegistry([FixtureSource(tool: .claude, host: .t3)])
        let context = AgentContext(home: home, now: now.addingTimeInterval(2), windows: [cursor], hosts: hosts)
        #expect(inbox.merge(moved.sessions(in: context)).closed == [card.id])
        #expect(inbox.cards.isEmpty && inbox.ordered.first?.canAnswerHooks == false)
    }
}

@Test func completionIsAnnouncedOnlyOncePerObservedTurnAcrossScansAndHooks() throws {
    let now = Date()
    func scan(_ tool: Tool, _ busy: Bool?, _ offset: TimeInterval) -> AgentScan {
        AgentRegistry([FixtureSource(tool: tool, host: .t3, busy: busy)])
            .sessions(in: AgentContext(now: now.addingTimeInterval(offset)))
    }
    var inbox = Inbox()
    #expect(inbox.merge(scan(.opencode, false, 0)).completed.isEmpty)
    #expect(inbox.merge(scan(.opencode, true, 1)).completed.isEmpty)
    #expect(inbox.merge(scan(.opencode, nil, 2)).completed.isEmpty)
    #expect(inbox.merge(scan(.opencode, false, 3)).completed.map(\.tool) == [.opencode])
    #expect(inbox.merge(scan(.opencode, false, 4)).completed.isEmpty)

    let stop = hook(.codex, "Stop")
    let key = try #require(stop.sessionKey)
    inbox.merge(scan(.codex, true, 5))
    #expect(inbox.merge(scan(.codex, false, 6)).completed.map(\.tool) == [.codex])
    inbox.markRead(key)
    #expect(inbox.apply(stop, sessionKey: key, host: .t3, at: now.addingTimeInterval(7)).completed.isEmpty)
    #expect(inbox.sessions[key]?.unread == false)
    inbox.merge(scan(.codex, true, 8))
    #expect(inbox.apply(stop, sessionKey: key, host: .t3, at: now.addingTimeInterval(9)).completed.count == 1)
    #expect(inbox.merge(scan(.codex, false, 10)).completed.isEmpty)
}
