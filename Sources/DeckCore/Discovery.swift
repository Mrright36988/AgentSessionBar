import Foundation

/// A Cursor window as described by the Claude Code extension's lock file (`~/.claude/ide/<port>.lock`).
public struct IDEWindow: Sendable, Equatable {
    public let pid: Int32
    public let workspaceFolders: [String]
    public let ideName: String

    public init(pid: Int32, workspaceFolders: [String], ideName: String) {
        self.pid = pid
        self.workspaceFolders = workspaceFolders
        self.ideName = ideName
    }

    /// True when `path` is one of the window's folders or sits under one of them.
    public func contains(path: String) -> Bool {
        let target = (path as NSString).standardizingPath
        return workspaceFolders.contains { folder in
            let root = (folder as NSString).standardizingPath
            return target == root || target.hasPrefix(root + "/")
        }
    }
}

public enum IDELocks {
    public static func parse(_ data: Data) -> IDEWindow? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = object["pid"] as? Int,
              let folders = object["workspaceFolders"] as? [String] else { return nil }
        return IDEWindow(pid: Int32(pid), workspaceFolders: folders, ideName: object["ideName"] as? String ?? "")
    }

    public static func load(directory: URL) -> [IDEWindow] {
        jsonFiles(in: directory, withExtension: "lock").compactMap(parse)
    }

    public static func cursorWindows(home: URL) -> [IDEWindow] {
        load(directory: home.appendingPathComponent(".claude/ide")).filter { $0.ideName == AgentHost.cursor.displayName }
    }
}

/// A live Claude Code process from the session registry (`~/.claude/sessions/<pid>.json`).
public struct ClaudeSession: Sendable, Equatable {
    public let pid: Int32
    public let sessionId: String
    public let cwd: String
    public let name: String
    public let status: String
    public let entrypoint: String
    /// When the session last changed between busy and idle (registry times are epoch milliseconds).
    public var activeAt: Date? = nil

    public var isFromIDE: Bool { entrypoint == "claude-vscode" }
}

public enum ClaudeRegistry {
    public static func parse(_ data: Data) -> ClaudeSession? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = object["pid"] as? Int,
              let sessionId = object["sessionId"] as? String,
              let cwd = object["cwd"] as? String else { return nil }
        let millis = (object["statusUpdatedAt"] ?? object["updatedAt"]) as? Double
        return ClaudeSession(pid: Int32(pid), sessionId: sessionId, cwd: cwd,
                             name: object["name"] as? String ?? "",
                             status: object["status"] as? String ?? "",
                             entrypoint: object["entrypoint"] as? String ?? "",
                             activeAt: millis.map { Date(timeIntervalSince1970: $0 / 1000) })
    }

    public static func load(directory: URL) -> [ClaudeSession] {
        snapshot(directory: directory).sessions
    }

    /// A missing or unreadable registry is not evidence that a process exited.
    static func snapshot(directory: URL) -> (sessions: [ClaudeSession], complete: Bool) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return ([], false)
        }
        var sessions: [ClaudeSession] = []
        var complete = true
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file), let session = parse(data) else { complete = false; continue }
            sessions.append(session)
        }
        return (sessions, complete)
    }

    /// Recheck a control request against current disk evidence, including before the first scan.
    public static func confirmsCursorHook(id: String, home: URL) -> Bool {
        let windows = IDELocks.cursorWindows(home: home)
        guard !windows.isEmpty,
              let live = liveIDESessions(load(directory: home.appendingPathComponent(".claude/sessions")))
                .first(where: { $0.sessionId == id }) else { return false }
        return AgentHost.confirmsCursor(.claude, id: id, cwd: live.cwd, windows: windows, hosts: HostIndex.load(home: home))
    }

    /// The live sessions running in an IDE. A `claude -p` that a session starts itself (a script run from a Bash
    /// tool call) inherits that session's CLAUDE_CODE_ENTRYPOINT=claude-vscode, so it registers as an IDE session
    /// too; it is told apart by another registered session among its ancestor processes.
    public static func liveIDESessions(_ sessions: [ClaudeSession],
                                       isAlive: (Int32) -> Bool = ClaudeRegistry.isAlive(pid:),
                                       parent: (Int32) -> Int32? = ClaudeRegistry.parentPID(of:)) -> [ClaudeSession] {
        let live = sessions.filter { isAlive($0.pid) }
        let pids = Set(live.map(\.pid))
        return live.filter { $0.isFromIDE && !descends(from: pids, pid: $0.pid, parent: parent) }
    }

    static func descends(from pids: Set<Int32>, pid: Int32, parent: (Int32) -> Int32?) -> Bool {
        var current = pid
        for _ in 0..<32 {
            guard let next = parent(current), next > 1, next != current else { return false }
            if pids.contains(next) { return true }
            current = next
        }
        return false
    }

    public static func isAlive(pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    public static func parentPID(of pid: Int32) -> Int32? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}

/// The first line of a Codex rollout file (`sessions/YYYY/MM/DD/rollout-*.jsonl`).
public struct CodexThread: Sendable, Equatable {
    public let id: String
    public let cwd: String
    public let originator: String
    public let file: URL
    public let isSubagent: Bool
    public let host: AgentHost?

    public var isFromIDE: Bool { host != nil }

    public func interactiveHost(in hosts: HostIndex) -> AgentHost? {
        guard let host, !hosts.excludes(.codex, id: id) else { return nil }
        return hosts.host(for: .codex, id: id) ?? host
    }
}

public enum CodexRollouts {
    public static func parseMeta(firstLine: Data, file: URL) -> CodexThread? {
        guard let object = try? JSONSerialization.jsonObject(with: firstLine) as? [String: Any], object["type"] as? String == "session_meta",
              let payload = object["payload"] as? [String: Any],
              let id = payload["id"] as? String, !id.isEmpty,
              let cwd = payload["cwd"] as? String else { return nil }
        let originator = payload["originator"] as? String ?? ""
        let source = payload["source"], threadSource = payload["thread_source"]
        let subagent = (source as? [String: Any])?["subagent"]
        let isSubagent = (subagent != nil && !(subagent is NSNull)) || source as? String == "subagent"
            || threadSource as? String == "subagent"
        // Older extension logs omit these fields. When supplied, both must describe an interactive user.
        let interactive = (source == nil || source as? String == "vscode")
            && (threadSource == nil || threadSource as? String == "user")
        return CodexThread(id: id, cwd: cwd, originator: originator, file: file, isSubagent: isSubagent,
                           host: interactive ? AgentHost.codex(originator: originator) : nil)
    }

    /// Threads whose rollout file changed within `window`, newest first.
    public static func recent(sessionsRoot: URL, within window: TimeInterval, now: Date = Date()) -> [CodexThread] {
        recentFiles(sessionsRoot: sessionsRoot, within: window, now: now).sorted { $0.modified > $1.modified }.map(\.thread)
    }

    static func recentFiles(sessionsRoot: URL, within window: TimeInterval, now: Date) -> [(modified: Date, thread: CodexThread)] {
        var found: [(Date, CodexThread)] = []
        CodexHomes.forEachLog(in: sessionsRoot, since: now.addingTimeInterval(-window)) { url, modified in
            guard let line = firstLine(of: url), let thread = parseMeta(firstLine: line, file: url) else { return }
            found.append((modified, thread))
        }
        return found
    }

    public static func firstLine(of url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var buffer = Data()
        while let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            if let newline = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                buffer.append(chunk[chunk.startIndex..<newline])
                return buffer
            }
            buffer.append(chunk)
        }
        return buffer.isEmpty ? nil : buffer
    }

    public static func latestActivity(in file: URL) -> (running: Bool, at: Date)? {
        guard let first = firstLine(of: file),
              let meta = try? JSONDecoder().decode(ActivityEvent.self, from: first), meta.type == "session_meta",
              let owner = meta.payload.id, !owner.isEmpty else { return nil }
        return latestActivity(in: file, owner: owner).map { ($0.running, $0.at) }
    }

    typealias Activity = (running: Bool, at: Date, resultPreview: String?, turnStartedAt: Date?)

    static func latestActivity(in file: URL, owner: String) -> Activity? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        var copiedHistory = false
        var currentTurn: String?
        var latest: Activity?

        func consume(_ line: Data) {
            guard let event = try? decoder.decode(ActivityEvent.self, from: line) else { return }
            let payload = event.payload
            if event.type == "session_meta", let id = payload.id {
                copiedHistory = id != owner
                return
            }
            guard event.type == "event_msg" else { return }
            if payload.type == "thread_settings_applied", let thread = payload.threadId {
                copiedHistory = thread != owner
                return
            }
            guard !copiedHistory, payload.threadId == nil || payload.threadId == owner,
                  let turn = payload.turnId, !turn.isEmpty, let timestamp = event.timestamp,
                  let at = fractional.date(from: timestamp) ?? standard.date(from: timestamp) else { return }
            if payload.type == "task_started" {
                guard currentTurn != turn else { return }
                currentTurn = turn
                latest = (true, at, nil, at)
            } else if ["task_complete", "turn_aborted", "task_aborted"].contains(payload.type),
                      currentTurn == nil || currentTurn == turn {
                if let start = latest?.turnStartedAt, at < start { return }
                currentTurn = turn
                let preview = payload.type == "task_complete" ? SessionObservation.preview(payload.lastAgentMessage?.string) : nil
                latest = (false, at, preview, latest?.turnStartedAt)
            }
        }

        do {
            var buffer = Data()
            while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    consume(Data(buffer[..<newline]))
                    buffer.removeSubrange(buffer.startIndex...newline)
                }
            }
            if !buffer.isEmpty { consume(buffer) }
        } catch { return nil }
        return latest
    }
}

private struct ActivityEvent: Decodable {
    struct Payload: Decodable {
        let id: String?
        let type: String?
        let threadId: String?
        let turnId: String?
        let lastAgentMessage: JSONValue?
    }
    let type: String
    let timestamp: String?
    let payload: Payload
}

private func jsonFiles(in directory: URL, withExtension ext: String) -> [Data] {
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == ext }.compactMap { try? Data(contentsOf: $0) }
}
