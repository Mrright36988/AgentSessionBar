import Foundation
import os

/// Rollout metadata chooses the host, never the project's path. Only Cursor needs a live IDE lock.
public struct CodexSource: AgentSource {
    public let tool: Tool = .codex
    private struct Cache: Sendable {
        var indexes: [URL: (modified: Date, names: [String: String])] = [:]
        var activities: [URL: (owner: String, modified: Date, activity: CodexRollouts.Activity?)] = [:]
    }
    private let cache = OSAllocatedUnfairLock(initialState: Cache())

    public init() {}

    public func sessions(in context: AgentContext) -> [SessionObservation] {
        let homes = CodexHomes.discover(userHome: context.home)
        var recent: [String: (thread: CodexThread, host: AgentHost, home: URL, modified: Date)] = [:]
        for (home, directory) in CodexHomes.directories(in: homes) {
            for (modified, thread) in CodexRollouts.recentFiles(sessionsRoot: directory, within: AgentContext.recentWindow, now: context.now) {
                guard let host = thread.interactiveHost(in: context.hosts),
                      host.target != .cursorWindow || AgentHost.confirmsCursor(tool, id: thread.id, cwd: thread.cwd,
                                                                              windows: context.windows, hosts: context.hosts),
                      modified > (recent[thread.id]?.modified ?? .distantPast) else { continue }
                recent[thread.id] = (thread, host, home, modified)
            }
        }

        let selected = recent.values.sorted { $0.modified > $1.modified }
        return cache.withLock { cache in
            let activeHomes = Set(selected.map(\.home))
            cache.indexes = cache.indexes.filter { activeHomes.contains($0.key) }
            for home in activeHomes {
                let index = home.appendingPathComponent("session_index.jsonl")
                let modified = try? index.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                if let modified, modified != cache.indexes[home]?.modified, let data = try? Data(contentsOf: index) {
                    cache.indexes[home] = (modified, Titles.codexThreadNames(in: data))
                }
            }
            let files = Set(selected.map(\.thread.file))
            cache.activities = cache.activities.filter { files.contains($0.key) }
            return selected.map { thread, host, home, modified in
                let cached = cache.activities[thread.file]
                if cached?.owner != thread.id || cached?.modified != modified {
                    let activity = CodexRollouts.latestActivity(in: thread.file, owner: thread.id)
                    cache.activities[thread.file] = (thread.id, modified, activity)
                }
                let activity = cache.activities[thread.file]?.activity
                let title = context.hosts.title(for: tool, id: thread.id) ?? cache.indexes[home]?.names[thread.id]
                return SessionObservation(id: thread.id, cwd: thread.cwd, title: title, busy: activity?.running,
                                          activeAt: activity?.at, host: host, resultPreview: activity?.resultPreview,
                                          turnStartedAt: activity?.turnStartedAt)
            }
        }
    }

    public func usage(in context: AgentContext) -> DailyTokens? {
        let homes = CodexHomes.discover(userHome: context.home)
        let tokens = CodexTokenUsageReader.today(codexHomes: homes, now: context.now, calendar: context.calendar)
        return tokens.responseCount > 0 || tokens.isPartial ? tokens : nil
    }
}
