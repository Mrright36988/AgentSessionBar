import Foundation

/// One snapshot per discovery pass. Only native handles, scoped to their agent, establish ownership.
public struct HostIndex: Sendable {
    private struct Key: Hashable, Sendable {
        let tool: Tool
        let id: String
    }

    struct DisplayAlias: Equatable, Sendable {
        fileprivate let chatID: String
        let title: String
        let project: String?
    }

    private var active: [Key: (host: AgentHost, owner: String?, title: String?, pendingReply: PendingReplyInfo?)] = [:]
    private var inactive: Set<Key> = []
    private var orcaHomes: [String: (chatID: String, hasBotContext: Bool)] = [:]
    private var orcaBotNames: [String: String]?

    public init() {}

    public static func load(home: URL) -> HostIndex {
        var index = HostIndex()
        if let t3 = ReadOnlySQLite(home.appendingPathComponent(".t3/userdata/statev2.sqlite")) {
            index.loadT3(t3)
        }
        let orca = home.appendingPathComponent("Library/Application Support/orca")
        if let db = ReadOnlySQLite(orca.appendingPathComponent("agent-session-domain.db")) {
            index.loadOrca(db, profile: ReadOnlySQLite(orca.appendingPathComponent("profiles/local-default/profile-state.db")))
        }
        return index
    }

    public func host(for tool: Tool, id: String) -> AgentHost? {
        active[Key(tool: tool, id: id)]?.host
    }

    public func excludes(_ tool: Tool, id: String) -> Bool {
        let key = Key(tool: tool, id: id)
        return inactive.contains(key) && active[key] == nil
    }

    public func title(for tool: Tool, id: String) -> String? {
        active[Key(tool: tool, id: id)]?.title
    }

    func displayAlias(for tool: Tool, session: SessionObservation, previous: DisplayAlias?) -> DisplayAlias? {
        guard session.host == .orca, session.title == "Home",
              let claim = active[Key(tool: tool, id: session.id)], claim.host == session.host,
              let owner = claim.owner, let home = orcaHomes[owner] else { return nil }
        // A locked profile is not a rename. Never reuse a name across a change of chat ownership.
        if orcaBotNames == nil, previous?.chatID == home.chatID { return previous }
        let name = orcaBotNames?[home.chatID]
        guard name != nil || home.hasBotContext else { return nil }
        return DisplayAlias(chatID: home.chatID, title: session.host.displayName, project: name?.isEmpty == false ? name : nil)
    }

    public func pendingReply(for tool: Tool, id: String, host: AgentHost) -> PendingReplyInfo? {
        guard let owner = active[Key(tool: tool, id: id)], owner.host == host, host != .unknown else { return nil }
        return owner.pendingReply
    }

    private mutating func loadT3(_ db: ReadOnlySQLite) {
        // T3 also has subagent threads without the delegated-task prefix.
        var lineage = ""
        db.query("SELECT 1 FROM pragma_table_info('orchestration_v2_projection_threads') WHERE name = 'payload_json'") { _ in
            lineage = "OR CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json, '$.lineage.relationshipToParent') END IS 'subagent'"
        }
        let withdrawn = """
            t.thread_id GLOB 'thread:delegated-task:*' \(lineage)
            OR t.archived_at IS NOT NULL OR t.deleted_at IS NOT NULL
            """
        db.query("""
            SELECT p.driver, json_extract(p.payload_json, '$.nativeThreadRef.nativeId'), t.title, \(withdrawn)
                   OR (nullif(t.active_provider_thread_id, '') IS NOT NULL AND t.active_provider_thread_id <> p.provider_thread_id),
                   t.thread_id
            FROM orchestration_v2_projection_provider_threads p
            JOIN orchestration_v2_projection_threads t ON t.thread_id = p.thread_id
            WHERE json_valid(p.payload_json)
            """) { record($0, host: .t3) }
        loadT3Replies(db, withdrawn: withdrawn)
    }

    private mutating func loadT3Replies(_ db: ReadOnlySQLite, withdrawn: String) {
        // Runtime requests own liveness, including message-mode questions on a still-running turn.
        // Only probe the indexed waiting items for a short preview; the projection can be absent.
        var question = "NULL"
        db.query("SELECT 1 FROM sqlite_schema WHERE name = 'orchestration_v2_projection_turn_items'") { _ in
            question = """
                (SELECT CASE WHEN json_type(i.payload_json, '$.questions[0].question') = 'text'
                             THEN substr(json_extract(i.payload_json, '$.questions[0].question'), 1, 120) END
                 FROM orchestration_v2_projection_turn_items i
                 WHERE i.thread_id = r.thread_id AND i.type = 'user_input_request' AND i.status = 'waiting'
                   AND i.provider_turn_id = r.provider_turn_id
                   AND CASE WHEN json_valid(i.payload_json) THEN json_extract(i.payload_json, '$.requestId') END = r.runtime_request_id
                 LIMIT 1)
                """
        }
        db.query("""
            SELECT p.driver, json_extract(p.payload_json, '$.nativeThreadRef.nativeId'),
                   r.runtime_request_id, r.created_at, \(question), r.thread_id
            FROM orchestration_v2_projection_runtime_requests r
            JOIN orchestration_v2_projection_provider_turns u ON u.thread_id = r.thread_id AND u.provider_turn_id = r.provider_turn_id
            JOIN orchestration_v2_projection_provider_threads p ON p.thread_id = u.thread_id AND p.provider_thread_id = u.provider_thread_id
            JOIN orchestration_v2_projection_threads t ON t.thread_id = p.thread_id AND t.active_provider_thread_id = p.provider_thread_id
            WHERE r.status = 'pending' AND r.kind = 'user_input' AND r.resolved_at IS NULL
              AND json_valid(p.payload_json) AND NOT (\(withdrawn))
            """) { row in
            guard let key = nativeKey(row), active[key]?.host == .t3, active[key]?.owner == row.text(5),
                  let id = row.text(2), !id.isEmpty, let stamp = row.text(3),
                  let at = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
                    ?? (try? Date.ISO8601FormatStyle().parse(stamp)) else { return }
            if let first = active[key]?.pendingReply, (first.createdAt, first.id) <= (at, id) { return }
            let text = row.text(4)?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            active[key]?.pendingReply = PendingReplyInfo(id: id, question: text?.isEmpty == false ? text : nil, createdAt: at)
        }
    }

    private mutating func loadOrca(_ db: ReadOnlySQLite, profile: ReadOnlySQLite?) {
        // A bot owns an Orca chat session, not a provider handle or a numbered folder.
        var bots: [String: String] = [:]
        let loaded = profile?.query("""
            SELECT json_extract(b.value, '$.chatSessionId'),
                   CASE WHEN json_type(b.value, '$.name') = 'text' THEN json_extract(b.value, '$.name') END
            FROM profile_state_documents d, json_each(CASE WHEN json_valid(d.payload) THEN d.payload END) b
            WHERE d.domain = 'bots' AND b.type = 'object'
            """) { row in
            guard let chat = row.text(0), !chat.isEmpty else { return }
            bots[chat] = row.text(1)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        if loaded == true { orcaBotNames = bots }

        // A resume can append another link for the same native ID. Prefer the proven lease, then the last link.
        db.query("""
            WITH handles AS (
                SELECT r.rowid AS session, h.key AS position, r.session_id AS chat,
                       json_extract(r.record_json, '$.provider') AS provider,
                       json_extract(r.record_json, '$.conversationName') AS title,
                       EXISTS(SELECT 1 FROM json_each(r.record_json, '$.botContextKeys') WHERE key IS NOT NULL) AS botContext,
                       json_extract(h.value, '$.handle.agent') AS agent,
                       json_extract(h.value, '$.handle.nativeId') AS native,
                       json_extract(h.value, '$.handle.provider') AS handleProvider,
                       json_extract(h.value, '$.handle.threadId') AS thread,
                       coalesce(json_extract(h.value, '$.linkId') = nullif(json_extract(r.record_json, '$.lease.provenHandleLinkId'), ''), 0) AS proven
                FROM agent_session_records r, json_each(r.record_json, '$.providerHandleChain') h
                WHERE json_valid(r.record_json) AND h.type = 'object'
            ), matched AS (
                SELECT *, CASE WHEN provider = agent THEN native
                               WHEN provider = 'codex' AND handleProvider = provider AND agent IS NULL AND native IS NULL THEN thread
                          END AS handleID
                FROM handles
            )
            SELECT provider, handleID, title,
                   row_number() OVER (PARTITION BY session ORDER BY proven DESC, position DESC) > 1,
                   CAST(session AS TEXT), chat, botContext
            FROM matched WHERE typeof(handleID) = 'text' AND handleID <> ''
            """) { row in
            record(row, host: .orca)
            if row.text(2) == "Home", let owner = row.text(4), let chat = row.text(5) {
                orcaHomes[owner] = (chat, row.integer(6) == 1)
            }
        }
    }

    private func nativeKey(_ row: ReadOnlySQLite.Row) -> Key? {
        guard let driver = row.text(0), !driver.isEmpty, let id = row.text(1), !id.isEmpty else { return nil }
        return Key(tool: driver == "claudeAgent" ? .claude : Tool(rawValue: driver), id: id)
    }

    private mutating func record(_ row: ReadOnlySQLite.Row, host: AgentHost) {
        guard let key = nativeKey(row), let owner = row.text(4) else { return }
        if row.integer(3) == 1 {
            inactive.insert(key)
        } else if let previous = active[key], previous.host != host || previous.owner != owner {
            // Different live threads can claim the same handle even inside one app.
            active[key] = (.unknown, nil, nil, nil)
        } else {
            let title = row.text(2)?.trimmingCharacters(in: .whitespacesAndNewlines)
            active[key] = (host, owner, title?.isEmpty == false ? title : active[key]?.title, nil)
        }
    }
}
