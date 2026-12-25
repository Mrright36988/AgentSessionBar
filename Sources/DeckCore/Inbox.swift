import Foundation

/// One hook invocation as forwarded by `agentsessionbar-hook`: `{"v":1,"tool":…,"event":…,"wait":…,"payload":{…}}`.
public struct HookEnvelope: Sendable, Codable, Equatable {
    public let tool: Tool
    public let event: String
    public let wait: Bool
    public let payload: JSONValue

    public init(tool: Tool, event: String, wait: Bool, payload: JSONValue) {
        self.tool = tool
        self.event = event
        self.wait = wait
        self.payload = payload
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tool = try values.decode(Tool.self, forKey: .tool)
        guard tool.acceptsHooks else {
            throw DecodingError.dataCorruptedError(forKey: .tool, in: values, debugDescription: "Unsupported hook tool")
        }
        event = try values.decode(String.self, forKey: .event)
        wait = try values.decode(Bool.self, forKey: .wait)
        payload = try values.decode(JSONValue.self, forKey: .payload)
    }

    public var sessionId: String? { payload["session_id"]?.string }
    public var sessionKey: String? { sessionId.map { Session.key(tool: tool, nativeID: $0) } }
}

public struct Question: Sendable, Equatable {
    public struct Option: Sendable, Equatable {
        public let label: String
        public let detail: String?
    }

    public let text: String
    public let header: String?
    public let options: [Option]
    public let multiSelect: Bool

    /// Parses the `questions` array of an AskUserQuestion tool input.
    static func parse(_ value: JSONValue?) -> [Question]? {
        guard let items = value?.array, !items.isEmpty else { return nil }
        let questions = items.compactMap { item -> Question? in
            guard let text = item["question"]?.string else { return nil }
            let options = (item["options"]?.array ?? []).compactMap { option in
                option["label"]?.string.map { Option(label: $0, detail: option["description"]?.string) }
            }
            return Question(text: text, header: item["header"]?.string, options: options,
                            multiSelect: item["multiSelect"]?.bool ?? false)
        }
        return questions.count == items.count ? questions : nil
    }
}

/// Something a session is blocked on until someone answers it, here or in the host app.
public struct Card: Sendable, Identifiable, Equatable {
    public enum Kind: Sendable, Equatable {
        case approval(toolName: String, input: JSONValue)
        case question([Question], input: JSONValue)
    }

    public let id: UUID
    public let sessionId: String
    public let tool: Tool
    public let holdsReply: Bool
    public let kind: Kind
    public let createdAt: Date

    public var toolName: String {
        switch kind {
        case .approval(let name, _): return name
        case .question: return "AskUserQuestion"
        }
    }

    /// True when a later PostToolUse with this tool and input shows the call already went ahead.
    func isSettled(byToolNamed name: String, input: JSONValue?) -> Bool {
        guard name == toolName, let input else { return false }
        switch kind {
        case .approval(_, let original): return original == input
        case .question(_, let original): return original["questions"] == input["questions"]
        }
    }
}

/// A read-only request in the host app. The agent can keep working while it waits for a reply.
public struct PendingReplyInfo: Equatable, Sendable {
    public let id: String
    public let question: String?
    public let createdAt: Date

    public init(id: String, question: String?, createdAt: Date) {
        self.id = id
        self.question = question
        self.createdAt = createdAt
    }
}

public struct Session: Sendable, Identifiable, Equatable {
    public let id: String
    public let nativeID: String
    public let tool: Tool
    public var host: AgentHost
    public var cwd: String
    public var title: String?
    fileprivate var displayAlias: HostIndex.DisplayAlias?
    public var lastMessage: String?
    public var permissionMode: String?
    public var transcriptPath: String?
    public var running = false
    public var unread = false
    public fileprivate(set) var pendingReply: PendingReplyInfo?
    /// A scan and a Stop hook can report the same turn, even after the user marks it read.
    fileprivate var completionAnnounced = false
    fileprivate var turnStartedAt: Date?
    /// Later confirmations advance the freshness check, but not the token used by notifications and undo.
    fileprivate var latestStateAt: Date?
    public var stateObservedAt: Date?
    public var updatedAt: Date

    /// Native IDs only have meaning within a tool. The length prefix keeps even delimited IDs distinct.
    public static func key(tool: Tool, nativeID: String) -> String {
        "\(tool.rawValue.utf8.count):\(tool.rawValue):\(nativeID)"
    }

    public init(id: String, tool: Tool, cwd: String, updatedAt: Date, nativeID: String? = nil, host: AgentHost = .cursor) {
        self.id = id
        self.nativeID = nativeID ?? id
        self.tool = tool
        self.host = host
        self.cwd = cwd
        self.updatedAt = updatedAt
    }

    public var project: String { (cwd as NSString).lastPathComponent }
    public var displayTitle: String { displayAlias?.title ?? (title?.isEmpty == false ? title! : project) }
    public var displaySubtitle: String {
        let name = displayAlias?.project ?? project
        return name.isEmpty ? sourceLabel : "\(sourceLabel) · \(name)"
    }
    public var sourceLabel: String {
        tool.displayName == host.displayName ? tool.displayName : "\(tool.displayName) · \(host.displayName)"
    }
    // Read access never implies a control channel. Only these two integrations are verified.
    public var canAnswerHooks: Bool { tool == .claude && host == .cursor }
    public var canQueue: Bool { tool == .codex && host == .cursor }

    fileprivate mutating func observe(running: Bool, at date: Date?) {
        if running {
            if !self.running { turnStartedAt = nil }
            unread = false
            lastMessage = nil
            completionAnnounced = false
        } else if self.running {
            unread = true
        }
        self.running = running
        latestStateAt = date
        if !completionAnnounced { stateObservedAt = date }
    }
}

/// Inbox order: blocked on you, then finished and unread, then running, then the rest.
public enum SessionState: Int, Sendable, Comparable, CaseIterable {
    case waiting, doneUnread, running, idle

    public static func < (lhs: SessionState, rhs: SessionState) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The deck's state, changed only by hook events, discovery and user actions. Pure, so it can be tested.
public struct Inbox: Sendable {
    public private(set) var sessions: [String: Session] = [:]
    public private(set) var cards: [UUID: Card] = [:]
    private var endedAt: [String: Date] = [:]
    private var lastScanAt = Date.distantPast

    public init() {}

    public struct Change: Sendable, Equatable {
        /// Only a card with `holdsReply` keeps its hook connected until it is closed.
        public var opened: Card?
        /// Cards this event settled elsewhere; their hooks must be released without a decision.
        public var closed: [UUID] = []
        /// New completions only; never replay a finished turn on initial discovery.
        public var completed: [Session] = []
    }

    @discardableResult
    public mutating func apply(_ envelope: HookEnvelope, cardId: UUID = UUID(), sessionKey: String? = nil,
                               host: AgentHost? = nil, at now: Date) -> Change {
        let payload = envelope.payload
        guard envelope.tool.acceptsHooks, let nativeID = envelope.sessionId, !nativeID.isEmpty else { return Change() }
        let key = Session.key(tool: envelope.tool, nativeID: nativeID)
        let sessionId = sessionKey ?? (sessions[key] == nil ? nativeID : key)
        if let end = endedAt[key], now <= end { return Change() }
        if let known = sessions[sessionId], known.tool != envelope.tool || known.nativeID != nativeID { return Change() }
        var change = Change()

        if envelope.event == "SessionEnd" {
            guard (sessions[sessionId]?.updatedAt ?? .distantPast) <= now else { return change }
            endedAt[key] = now
            change.closed = closeCards { $0.sessionId == sessionId }
            sessions[sessionId] = nil
            return change
        }

        // A session keeps the directory it started in: hooks report the shell's current directory,
        // which moves whenever the agent runs `cd`.
        var session = sessions[sessionId] ?? Session(id: sessionId, tool: envelope.tool,
                                                    cwd: payload["cwd"]?.string ?? "", updatedAt: now, nativeID: nativeID)
        if let host, host != session.host {
            session.host = host
            session.displayAlias = nil
            session.pendingReply = nil
        }
        session.updatedAt = now
        if session.cwd.isEmpty, let cwd = payload["cwd"]?.string { session.cwd = cwd }
        if let mode = payload["permission_mode"]?.string { session.permissionMode = mode }
        if let path = payload["transcript_path"]?.string { session.transcriptPath = path }

        switch envelope.event {
        case "UserPromptSubmit":
            session.observe(running: true, at: now)
            session.turnStartedAt = nil
            change.closed = closeCards { $0.sessionId == sessionId }
        case "PermissionRequest" where envelope.wait:
            session.observe(running: true, at: now)
            let toolName = payload["tool_name"]?.string ?? "?"
            let input = payload["tool_input"] ?? .null
            let kind: Card.Kind = toolName == "AskUserQuestion"
                ? Question.parse(input["questions"]).map { .question($0, input: input) } ?? .approval(toolName: toolName, input: input)
                : .approval(toolName: toolName, input: input)
            let card = Card(id: cardId, sessionId: sessionId, tool: envelope.tool,
                            holdsReply: session.canAnswerHooks, kind: kind, createdAt: now)
            cards[card.id] = card
            change.opened = card
        case "PostToolUse":
            session.observe(running: true, at: now)
            let toolName = payload["tool_name"]?.string ?? ""
            change.closed = closeCards { $0.sessionId == sessionId && $0.isSettled(byToolNamed: toolName, input: payload["tool_input"]) }
        case "Stop", "StopFailure":
            session.observe(running: false, at: now)
            if let message = payload["last_assistant_message"]?.string, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                session.lastMessage = message
            }
            change.closed = closeCards { $0.sessionId == sessionId }
            if !session.completionAnnounced {
                session.unread = true
                session.completionAnnounced = true
                change.completed.append(session)
            }
        default:
            break
        }
        sessions[sessionId] = session
        return change
    }

    /// Refreshes a discovered session. Only a newer timestamped state observation can correct hook state;
    /// untimed or older scans cannot undo a prompt or stop. Pending cards still take priority.
    public mutating func discovered(id: String, tool: Tool, cwd: String, title: String?, busy: Bool?,
                                    activeAt: Date? = nil, nativeID: String? = nil, host: AgentHost? = nil,
                                    pendingReply: PendingReplyInfo? = nil, at now: Date) {
        let item = SessionObservation(id: nativeID ?? sessions[id]?.nativeID ?? id, cwd: cwd, title: title, busy: busy,
                                      activeAt: activeAt, host: host ?? sessions[id]?.host ?? .cursor)
        var change = Change()
        refresh(item, id: id, tool: tool, pendingReply: pendingReply, at: now, change: &change)
    }

    private mutating func refresh(_ item: SessionObservation, id: String, tool: Tool, pendingReply: PendingReplyInfo?, readAt: Date? = nil,
                                  displayAlias: HostIndex.DisplayAlias? = nil,
                                  stopped: Bool = false, conflict: Bool = false, at now: Date, change: inout Change) {
        let busy = stopped ? nil : item.busy
        let activeAt = item.activeAt
        // A recently closed rollout can remain on disk, even with a fresh mtime or title.
        if let end = endedAt[Session.key(tool: tool, nativeID: item.id)], now.timeIntervalSince(end) <= AgentContext.recentWindow {
            guard now > end, busy != nil, let activeAt, (item.turnStartedAt ?? activeAt) > end else { return }
        }
        var session = sessions[id] ?? Session(id: id, tool: tool, cwd: item.cwd, updatedAt: activeAt ?? now, nativeID: item.id)
        session.host = conflict ? .unknown : item.host
        session.displayAlias = displayAlias
        session.pendingReply = pendingReply
        if let activeAt, activeAt > session.updatedAt { session.updatedAt = activeAt }
        if !item.cwd.isEmpty { session.cwd = item.cwd }  // the registry records where the session started
        if conflict { session.title = nil }
        else if let title = item.title, !title.isEmpty { session.title = title }

        var finished = false
        if let busy, sessions[id] == nil || activeAt.map({ observed in
            session.latestStateAt.map { observed > $0 } ?? true
        }) == true {
            // A whole turn may have elapsed between scans. Only its own start proves a new completion.
            if !busy, let previous = session.latestStateAt, let start = item.turnStartedAt, let activeAt,
               previous < start, start <= activeAt {
                session.observe(running: true, at: start)
            }
            finished = session.running && !busy
            session.observe(running: busy, at: activeAt)
            if busy || finished { session.turnStartedAt = item.turnStartedAt }
            if finished {
                change.closed += closeCards { $0.sessionId == id && !$0.holdsReply }
                session.lastMessage = item.resultPreview
            }
        }
        if !conflict, let readAt, state(of: session) == .doneUnread,
           let completedAt = session.latestStateAt ?? session.stateObservedAt, readAt >= completedAt {
            session.unread = false
            session.completionAnnounced = true
        }
        if finished && state(of: session) == .doneUnread {
            session.completionAnnounced = true
            change.completed.append(session)
        }
        // A Stop can arrive before the rollout has its final text. Require the same observed start
        // or a turn interval containing that hook; never replace the hook's own message.
        if busy == false, session.completionAnnounced, session.lastMessage == nil, let preview = item.resultPreview,
           let start = item.turnStartedAt, let activeAt, let token = session.stateObservedAt,
           session.turnStartedAt == start || (session.turnStartedAt == nil && start <= token && token <= activeAt) {
            session.turnStartedAt = start
            session.lastMessage = preview
        }
        sessions[id] = session
    }

    /// Reconcile one complete off-thread scan. A hook received during it is newer than this snapshot.
    @discardableResult
    public mutating func merge(_ scan: AgentScan) -> Change {
        // A reply can be resolved or withdrawn without changing the agent's last activity.
        guard scan.now >= lastScanAt else { return Change() }
        lastScanAt = scan.now
        endedAt = endedAt.filter { scan.now.timeIntervalSince($0.value) <= AgentContext.recentWindow }
        var change = Change()
        var seen: Set<String> = []
        for (tool, batch) in scan.batches {
            for item in batch.sessions where !batch.retired.contains(item.id) && !scan.hosts.excludes(tool, id: item.id) {
                let key = Session.key(tool: tool, nativeID: item.id)
                seen.insert(key)
                guard (sessions[key]?.updatedAt ?? .distantPast) <= scan.now else { continue }
                refresh(item, id: key, tool: tool, pendingReply: scan.hosts.pendingReply(for: tool, id: item.id, host: item.host),
                        readAt: scan.hosts.readAt(for: tool, id: item.id, host: item.host),
                        displayAlias: scan.hosts.displayAlias(for: tool, session: item, previous: sessions[key]?.displayAlias),
                        stopped: batch.stopped.contains(item.id), conflict: scan.hosts.host(for: tool, id: item.id) == .unknown,
                        at: scan.now, change: &change)
            }
        }
        // Informational cards have no connected hook to release them on disconnect. They expire with
        // the session. Real approvals remain pinned while their verified window owns the session.
        var held: Set<String> = []
        for card in cards.values where card.holdsReply {
            guard let session = sessions[card.sessionId], scan.batches[session.tool] != nil, session.updatedAt <= scan.now else { continue }
            if session.canAnswerHooks && AgentHost.confirmsCursor(session.tool, id: session.nativeID, cwd: session.cwd,
                                                                  windows: scan.windows, hosts: scan.hosts) {
                held.insert(session.id)
            } else {
                cards[card.id] = nil
                change.closed.append(card.id)
            }
        }
        for session in sessions.values where session.updatedAt <= scan.now && !held.contains(session.id) {
            guard let batch = scan.batches[session.tool] else { continue }
            if session.running && batch.stopped.contains(session.nativeID) {
                sessions[session.id]?.observe(running: false, at: scan.now)
                sessions[session.id]?.unread = false
            }
            guard !seen.contains(session.id) else { continue }
            let live = scan.liveHosts[session.tool] == session.host
            let retired = batch.retired.contains(session.nativeID) || scan.hosts.excludes(session.tool, id: session.nativeID)
            let expired = scan.now.timeIntervalSince(session.updatedAt) > AgentContext.recentWindow
            if live || retired || expired {
                if retired { endedAt[Session.key(tool: session.tool, nativeID: session.nativeID)] = scan.now }
                change.closed += removeSession(session.id)
            } else if session.pendingReply != nil {
                // Logs retain recent metadata, but requests need a currently observed session.
                sessions[session.id]?.pendingReply = nil
            }
        }
        return change
    }

    public mutating func removeSession(_ id: String) -> [UUID] {
        sessions[id] = nil
        return closeCards { $0.sessionId == id }
    }

    public mutating func removeCard(_ id: UUID) {
        cards[id] = nil
    }

    public mutating func markRead(_ sessionId: String) {
        guard var session = sessions[sessionId], state(of: session) == .doneUnread else { return }
        session.unread = false
        // Acknowledging a directly discovered completion also consumes any late Stop for this turn.
        session.completionAnnounced = true
        sessions[sessionId] = session
    }

    @discardableResult
    public mutating func restoreUnread(_ sessionID: String, observedAt: Date?) -> Bool {
        guard let observedAt, let session = sessions[sessionID], session.completionAnnounced,
              session.stateObservedAt == observedAt, state(of: session) == .idle else { return false }
        sessions[sessionID]?.unread = true
        return true
    }

    public func state(of session: Session) -> SessionState {
        if cards.values.contains(where: { $0.sessionId == session.id }) { return .waiting }
        if session.running { return .running }
        return session.unread ? .doneUnread : .idle
    }

    public func cards(for sessionId: String) -> [Card] {
        cards.values.filter { $0.sessionId == sessionId }.sorted { $0.createdAt < $1.createdAt }
    }

    public var ordered: [Session] {
        sessions.values.sorted {
            let (a, b) = (state(of: $0), state(of: $1))
            return a != b ? a < b : $0.updatedAt > $1.updatedAt
        }
    }

    public var waitingCount: Int { Set(cards.values.map(\.sessionId)).count }

    private func showsPendingReply(_ session: Session) -> Bool {
        session.pendingReply != nil && state(of: session) != .waiting
    }

    public var pendingSessions: [Session] { ordered.filter(showsPendingReply) }

    public var attentionCount: Int { waitingCount + sessions.values.count(where: showsPendingReply) }

    public func visibleSessions(in state: SessionState) -> [Session] {
        ordered.filter { self.state(of: $0) == state && !showsPendingReply($0) }
    }

    private mutating func closeCards(where match: (Card) -> Bool) -> [UUID] {
        let ids = cards.values.filter(match).map(\.id)
        ids.forEach { cards[$0] = nil }
        return ids
    }
}
