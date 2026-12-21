import Foundation
import os

public struct ClaudeSource: AgentSource {
    public let tool: Tool = .claude
    private let transcripts = OSAllocatedUnfairLock(initialState: [URL: ClaudeTranscript]())

    public init() {}

    public func sessions(in context: AgentContext) -> [SessionObservation] {
        sessionBatch(in: context).sessions
    }

    public func sessionBatch(in context: AgentContext) -> SessionBatch {
        let recent = context.now.addingTimeInterval(-AgentContext.recentWindow)...context.now
        let directory = context.home.appendingPathComponent(".claude/sessions")
        let registry = ClaudeRegistry.snapshot(directory: directory)
        let live = registry.sessions.filter { ClaudeRegistry.isAlive(pid: $0.pid) }
        let pids = Set(live.map(\.pid))
        let ide = ClaudeRegistry.liveIDESessions(live, isAlive: { _ in true })
        let desktop = live.filter { session in
            // The SDK is also used for headless probes. Only a native handle proves an interactive host.
            let linked = session.entrypoint == "sdk-cli" && context.hosts.host(for: tool, id: session.sessionId) != nil
            return (linked || session.entrypoint == "claude-desktop")
                && !ClaudeRegistry.descends(from: pids, pid: session.pid, parent: ClaudeRegistry.parentPID(of:))
        }
        var found: [String: SessionObservation] = [:]
        var archived: Set<String> = []
        for session in ide + desktop {
            let id = session.sessionId
            guard !id.isEmpty, !context.hosts.excludes(tool, id: id) else { continue }
            let host = context.hosts.host(for: tool, id: id) ?? (session.isFromIDE ? .cursor : .claude)
            if host != .cursor, let at = session.activeAt, !recent.contains(at) { continue }
            let busy: Bool? = switch session.status {
            case "busy": true
            case "idle": false
            default: nil
            }
            found[id] = SessionObservation(id: id, cwd: session.cwd, title: context.hosts.title(for: tool, id: id),
                                           busy: busy, activeAt: session.activeAt, host: host)
        }

        let root = context.home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        let records = ResponseLogs.files(in: root, since: recent.lowerBound, descend: { level, _ in level < 3 },
                                         include: { level, url in level == 3 && url.pathExtension == "json" })
        let decoder = JSONDecoder()
        for file in records.urls {
            guard let data = try? Data(contentsOf: file), let record = try? decoder.decode(ClaudeDesktop.self, from: data),
                  !record.cliSessionId.isEmpty, !context.hosts.excludes(tool, id: record.cliSessionId) else { continue }
            let id = record.cliSessionId
            if record.isArchived == true {
                if found[id]?.host == .claude || (found[id] == nil && context.hosts.host(for: tool, id: id) == nil) {
                    found[id] = nil
                    archived.insert(id)
                }
                continue
            }
            let at = Date(timeIntervalSince1970: record.lastActivityAt / 1000)
            guard recent.contains(at) else { continue }
            let current = found[id]
            found[id] = SessionObservation(id: id, cwd: current?.cwd ?? record.cwd, title: current?.title ?? record.title,
                                           busy: current?.busy, activeAt: current?.activeAt ?? at, host: current?.host ?? .claude)
        }

        // Closed Cursor tabs disappear with the registry. T3/Orca can retain a recent interactive thread.
        let registered = Set(live.map(\.sessionId))
        let projects = context.home.appendingPathComponent(".claude/projects")
        let files = ResponseLogs.files(in: projects, descend: { level, _ in level < 2 }) { level, file in
            guard level == 2, file.pathExtension == "jsonl" else { return false }
            let id = file.deletingPathExtension().lastPathComponent
            if let session = found[id] { return session.title == nil }
            guard !registered.contains(id), context.hosts.host(for: tool, id: id) != nil,
                  let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
            return modified >= recent.lowerBound
        }
        let metadata = transcripts.withLock { cache in
            let active = Set(files.urls)
            cache = cache.filter { active.contains($0.key) }
            for file in files.urls {
                let id = file.deletingPathExtension().lastPathComponent
                let linked = context.hosts.host(for: tool, id: id) != nil
                cache[file, default: ClaudeTranscript()].update(file, id: id, linked: linked)
            }
            return cache
        }
        for (file, info) in metadata {
            let id = file.deletingPathExtension().lastPathComponent
            let current = found[id]
            guard let host = current?.host ?? context.hosts.host(for: tool, id: id), let cwd = current?.cwd ?? info.cwd else { continue }
            if current == nil, !recent.contains(info.activeAt ?? .distantPast) { continue }
            found[id] = SessionObservation(id: id, cwd: cwd, title: context.hosts.title(for: tool, id: id) ?? info.title,
                                           busy: current?.busy, activeAt: current?.activeAt ?? info.activeAt, host: host)
        }
        let sessions = found.values.sorted { ($0.activeAt ?? .distantPast) > ($1.activeAt ?? .distantPast) }
        // A metadata-only session has no live process only if the registry was readable. Unknown status
        // on a still-registered process must leave the previous observation alone.
        let stopped = registry.complete ? Set(found.keys).subtracting(registered) : []
        return SessionBatch(sessions: sessions, retired: archived.subtracting(found.keys), stopped: stopped)
    }

    public func usage(in context: AgentContext) -> DailyTokens? {
        let root = context.home.appendingPathComponent(".claude/projects")
        var totals = DailyResponses(context)
        // Project transcripts and <project>/<session>/subagents/**/*.jsonl, including nested agents.
        let logs = ResponseLogs.files(in: root, since: totals.day.lowerBound, descend: { level, url in
            level != 3 || url.lastPathComponent == "subagents"
        }, include: { level, url in (level == 2 || level >= 4) && url.pathExtension == "jsonl" })
        totals.isPartial = logs.isPartial
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        for file in logs.urls {
            do {
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                try ResponseLogs.lines(in: handle) { line in
                    guard !line.isEmpty else { return }
                    do {
                        guard try decoder.decode(ResponseLogs.Header.self, from: line).type == "assistant" else { return }
                        let record = try decoder.decode(ClaudeResponse.self, from: line)
                        guard totals.day.contains(try claudeDate(record.timestamp)) else { return }
                        let usage = record.message.usage
                        totals.add(message: record.message.id, request: record.requestId, input: usage.inputTokens,
                                   read: usage.cacheReadInputTokens ?? 0, write: usage.cacheCreationInputTokens ?? 0,
                                   output: usage.outputTokens)
                    } catch { totals.isPartial = true }
                }
            } catch { totals.isPartial = true }
        }
        return totals.result
    }
}

private struct ClaudeDesktop: Decodable {
    let cliSessionId: String
    let cwd: String
    let title: String?
    let isArchived: Bool?
    let lastActivityAt: Double
}

private struct ClaudeTranscript: Sendable {
    private static let titleKey = Data(#""aiTitle""#.utf8)

    private struct Event: Decodable {
        let sessionId: String
        let entrypoint: String
        let isSidechain: Bool?
        let cwd: String
        let timestamp: String
    }

    var offset: UInt64 = 0
    var title: String?
    var cwd: String?
    var activeAt: Date?

    mutating func update(_ file: URL, id: String, linked: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd(), end != offset else { return }
        if end < offset { self = ClaudeTranscript() }
        let decoder = JSONDecoder()
        do {
            try handle.seek(toOffset: offset)
            try ResponseLogs.lines(in: handle, completeOnly: true) { line in
                offset += UInt64(line.count + 1)
                if line.range(of: Self.titleKey) != nil { title = Titles.claudeAITitle(in: line) ?? title }
                guard linked, let event = try? decoder.decode(Event.self, from: line), event.sessionId == id,
                      event.isSidechain != true, event.entrypoint == "sdk-cli" || event.entrypoint == "claude-vscode",
                      let date = try? claudeDate(event.timestamp) else { return }
                cwd = cwd ?? event.cwd
                activeAt = date
            }
        } catch { return }
    }
}

private func claudeDate(_ text: String) throws -> Date {
    if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
    return try Date.ISO8601FormatStyle().parse(text)
}

private struct ClaudeResponse: Decodable {
    struct Usage: Decodable {
        let inputTokens: Int
        let cacheCreationInputTokens: Int?
        let cacheReadInputTokens: Int?
        let outputTokens: Int
    }
    struct Message: Decodable {
        let id: String
        let usage: Usage
    }
    let timestamp: String
    let requestId: String?
    let message: Message
}
