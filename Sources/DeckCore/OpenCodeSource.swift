import Foundation

/// OpenCode v2 stores interactive sessions and individual model responses in the same local database.
public struct OpenCodeSource: AgentSource {
    public let tool: Tool = .opencode

    public init() {}

    private func database(in home: URL) -> URL {
        if home == FileManager.default.homeDirectoryForCurrentUser,
           let path = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path).appendingPathComponent("opencode/opencode.db")
        }
        return home.appendingPathComponent(".local/share/opencode/opencode.db")
    }

    public func sessions(in context: AgentContext) -> [SessionObservation] {
        sessionBatch(in: context).sessions
    }

    public func sessionBatch(in context: AgentContext) -> SessionBatch {
        guard let db = ReadOnlySQLite(database(in: context.home)) else { return SessionBatch() }
        // Older databases can still report session state without the message table or outcome columns.
        return readSessions(db, in: context, preview: Self.previewSQL)
            ?? readSessions(db, in: context, preview: "NULL") ?? SessionBatch()
    }

    // Sequence numbers have gaps. Check the two actual tail positions, never search back for a successful reply.
    private static let previewSQL = """
        CASE WHEN s.time_archived IS NULL AND s.idle_outcome = 'succeeded'
            AND s.time_idle BETWEEN ?1 AND ?2 AND s.time_busy BETWEEN 1 AND s.time_idle
            AND (SELECT type = 'idle' AND time_created = s.time_idle
                     AND coalesce(CASE WHEN json_valid(data) THEN data ->> '$.outcome' END, s.idle_outcome) = 'succeeded'
                 FROM session_message WHERE session_id = s.id ORDER BY seq DESC LIMIT 1)
        THEN (
            SELECT CASE WHEN type = 'assistant' AND time_created BETWEEN s.time_busy AND s.time_idle AND json_valid(data)
                THEN CASE WHEN data ->> '$.finish' = 'stop' AND data ->> '$.error' IS NULL
                    AND (json_type(data, '$.time.completed') IS NULL
                         OR data ->> '$.time.completed' BETWEEN s.time_busy AND s.time_idle)
                    AND data ->> '$.content[#-1].type' = 'text' AND json_type(data, '$.content[#-1].text') = 'text'
                THEN substr(data ->> '$.content[#-1].text', 1, \(SessionObservation.previewLimit)) END
            END
            FROM session_message WHERE session_id = s.id ORDER BY seq DESC LIMIT 1 OFFSET 1)
        END
        """

    private func readSessions(_ db: ReadOnlySQLite, in context: AgentContext, preview: String) -> SessionBatch? {
        let now = milliseconds(context.now)
        let start = milliseconds(context.now.addingTimeInterval(-AgentContext.recentWindow))
        var sessions: [SessionObservation] = []
        var archived: Set<String> = []
        let complete = db.query("""
            SELECT id, directory, title, time_busy, time_idle, time_archived IS NOT NULL, \(preview) FROM session_v2 s
            WHERE parent_id IS NULL AND (time_updated BETWEEN ?1 AND ?2 OR time_archived BETWEEN ?1 AND ?2)
            ORDER BY time_updated DESC
            """, [start, now]) { row in
            guard let id = row.text(0), !id.isEmpty else { return }
            if row.integer(5) == 1 { archived.insert(id); return }
            guard let cwd = row.text(1), !context.hosts.excludes(tool, id: id) else { return }
            // time_updated covers renames and other metadata edits, not just changes in running state.
            func timestamp(_ column: Int32) -> Date? {
                guard let value = row.integer(column), value > 0, value <= now else { return nil }
                return Date(timeIntervalSince1970: Double(value) / 1000)
            }
            let busy = timestamp(3), idle = timestamp(4)
            let last = [busy, idle].compactMap { $0 }.max()
            sessions.append(SessionObservation(
                id: id, cwd: cwd, title: context.hosts.title(for: tool, id: id) ?? row.text(2),
                busy: last.map { $0 != idle }, activeAt: last, host: context.hosts.host(for: tool, id: id) ?? .unknown,
                resultPreview: SessionObservation.preview(row.text(6)), turnStartedAt: busy))
        }
        return complete ? SessionBatch(sessions: sessions, retired: archived) : nil
    }

    public func usage(in context: AgentContext) -> DailyTokens? {
        let file = database(in: context.home)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard let db = ReadOnlySQLite(file), let day = context.calendar.dateInterval(of: .day, for: context.now),
              let previous = context.calendar.date(byAdding: .day, value: -1, to: day.start) else {
            return DailyTokens(isPartial: true)
        }
        let start = milliseconds(day.start), end = milliseconds(min(day.end, context.now))
        var result = DailyTokens()
        var seen: Set<String> = []
        let decoder = JSONDecoder()
        // Creation is indexed, completion isn't. Include yesterday for responses in flight at midnight.
        // Project only usage metadata: never bring message bodies, error details or session totals into Swift.
        let finished = db.query("""
            SELECT id, time_created, CASE WHEN json_valid(data) THEN json_object(
                'completed', data -> '$.time.completed',
                'responseID', CASE WHEN json_type(data, '$.native.responseId') = 'text' THEN data ->> '$.native.responseId' END,
                'error', nullif(json_type(data, '$.error'), 'null'), 'input', data -> '$.tokens.input',
                'read', data -> '$.tokens.cache.read', 'write', data -> '$.tokens.cache.write',
                'output', data -> '$.tokens.output', 'reasoning', data -> '$.tokens.reasoning') END
            FROM session_message
            WHERE type = 'assistant' AND time_created >= ? AND time_created < ?
            ORDER BY time_created
            """, [milliseconds(previous), end]) { row in
            guard let json = row.text(2), let response = try? decoder.decode(Response.self, from: Data(json.utf8)) else {
                if let created = row.integer(1), created >= start { result.isPartial = true }
                return
            }
            guard let completed = response.completed, completed < end else { return }
            let read = response.read ?? 0, write = response.write ?? 0, reasoning = response.reasoning ?? 0
            guard let input = response.input, let output = response.output else {
                if completed >= start && response.error == nil { result.isPartial = true }
                return
            }
            let counts = [input, read, write, output, reasoning]
            guard counts.contains(where: { $0 != 0 }) else { return }
            let key: String
            if let native = response.responseID?.trimmingCharacters(in: .whitespacesAndNewlines), !native.isEmpty {
                key = "response:" + native
            } else if let id = row.text(0), !id.isEmpty {
                key = "message:" + id
            } else {
                if completed >= start { result.isPartial = true }
                return
            }
            guard !seen.contains(key) else { return }
            // Checking the combined total also ensures the cached subtotal and each individual sum fit.
            var remaining = Int.max - result.totalTokens
            for count in counts {
                guard count >= 0, count <= remaining else {
                    if completed >= start { result.isPartial = true }
                    return
                }
                remaining -= count
            }
            seen.insert(key)
            guard completed >= start else { return }
            result.inputTokens += input + read + write
            result.cachedInputTokens += read
            result.outputTokens += output + reasoning
            result.responseCount += 1
        }
        if !finished { result.isPartial = true }
        return result.responseCount > 0 || result.isPartial ? result : nil
    }

    private func milliseconds(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }

    private struct Response: Decodable {
        let completed: Int?
        let responseID: String?
        let error: String?
        let input, read, write, output, reasoning: Int?
    }
}
