import Foundation
import os

public struct DeepSeekSource: AgentSource {
    public let tool: Tool = .deepseek
    private let zstd: URL?
    private let delegation = OSAllocatedUnfairLock(initialState: [URL: Bool]())
    private let turns = OSAllocatedUnfairLock(initialState: [URL: (busy: Bool, at: Date)]())

    public init() {
        self.init(isExecutable: FileManager.default.isExecutableFile(atPath:))
    }

    init(isExecutable: (String) -> Bool) {
        zstd = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"].first(where: isExecutable).map { URL(fileURLWithPath: $0) }
    }

    public func sessions(in context: AgentContext) -> [SessionObservation] {
        let recent = context.now.addingTimeInterval(-AgentContext.recentWindow)...context.now
        let root = context.home.appendingPathComponent(".dsh/storages/session_projcache/sessions")
        let files = ResponseLogs.files(in: root, since: recent.lowerBound, descend: { _, _ in false },
                                       include: { _, file in file.lastPathComponent.hasPrefix("session") && file.pathExtension == "json" })
        let active = Set(files.urls)
        turns.withLock { $0 = $0.filter { active.contains($0.key) } }
        let known = delegation.withLock { cached in
            cached = cached.filter { active.contains($0.key) }
            return cached
        }
        var unchecked: [String: URL] = [:]
        var found: [String: SessionObservation] = [:]
        for file in files.urls {
            let id = file.deletingPathExtension().lastPathComponent
            guard known[file] != true, !context.hosts.excludes(tool, id: id), let data = try? Data(contentsOf: file),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["version"] as? Int == 7,
                  let record = object["record"] as? [String: Any], let identity = record["identity"] as? [String: Any],
                  let cwd = identity["cwd"] as? String, (identity["delegationDepth"] as? Int ?? 0) == 0,
                  let rows = record["rows"] as? [String: [String: Any]] else { continue }
            func value(_ key: String) -> [String: Any]? { rows[key]?["val"] as? [String: Any] }
            guard let meta = value("sessionListMetadata"), meta["blank"] as? Bool == false,
                  value("subagentTiming")?["descriptorSeen"] as? Bool != true,
                  let millis = meta["lastPromptAt"] as? Double ?? identity["createdAt"] as? Double else { continue }
            let lastMessage = value("timeContext")?["lastMessageTime"] as? Double
            let at = Date(timeIntervalSince1970: max(millis, lastMessage ?? millis) / 1000)
            guard recent.contains(at) else { continue }
            if known[file] == nil, identity["delegationDepth"] == nil { unchecked[id] = file }
            let boundary = value("turnBoundary")?["openTurnStartSeq"]
            let busy = boundary is NSNull ? false : (boundary as? Int).map { _ in true }
            let title = context.hosts.title(for: tool, id: id) ?? rows["title"]?["val"] as? String
            let observed = busy.map { observedAt(file, busy: $0, activity: at, now: context.now) } ?? at
            found[id] = SessionObservation(id: id, cwd: cwd, title: title, busy: busy, activeAt: observed,
                                           host: context.hosts.host(for: tool, id: id) ?? .deepseek)
        }

        // The projection can omit delegationDepth. Check the immutable header once per visible session.
        if !unchecked.isEmpty, zstd != nil {
            for file in logs(in: context, since: recent.lowerBound).urls {
                let id = file.deletingLastPathComponent().lastPathComponent
                guard let projection = unchecked[id], let child = isChild(file, id: id) else { continue }
                delegation.withLock { $0[projection] = child }
                if child { found[id] = nil }
            }
        }
        return found.values.sorted { ($0.activeAt ?? .distantPast) > ($1.activeAt ?? .distantPast) }
    }

    // A turn can end without another message. Only use the cache write time to date an explicit transition.
    private func observedAt(_ file: URL, busy: Bool, activity: Date, now: Date) -> Date {
        turns.withLock { previous in
            var at = activity
            if let last = previous[file], last.at >= activity {
                guard last.busy != busy else { return last.at }
                let updated = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                if let updated, updated > last.at, updated <= now { at = updated }
                else { at = now }
            }
            previous[file] = (busy, at)
            return at
        }
    }

    public func usage(in context: AgentContext) -> DailyTokens? {
        guard FileManager.default.fileExists(atPath: context.home.appendingPathComponent(".dsh").path) else { return nil }
        guard zstd != nil else { return DailyTokens(isPartial: true) }
        var totals = DailyResponses(context)
        let files = logs(in: context, since: totals.day.lowerBound)
        totals.isPartial = files.isPartial
        let decoder = JSONDecoder()
        for file in files.urls {
            let id = file.deletingLastPathComponent().lastPathComponent
            var first = true, valid = false
            do {
                let complete = try decompress(file) { handle in
                    try ResponseLogs.lines(in: handle) { line in
                        do {
                            if first {
                                first = false
                                let header = try decoder.decode(HarnessHeader.self, from: line)
                                valid = header.type == "session" && header.id == id
                                return
                            }
                            guard valid, !line.isEmpty, try decoder.decode(ResponseLogs.Header.self, from: line).type == "assistant/message" else { return }
                            let response = try decoder.decode(HarnessResponse.self, from: line)
                            guard totals.day.contains(Date(timeIntervalSince1970: response.time / 1000)) else { return }
                            let usage = response.data.usage
                            totals.add(message: response.data.message.id, input: usage.inputTokens, read: usage.cacheReadTokens ?? 0,
                                       write: usage.cacheWriteTokens ?? 0, output: usage.outputTokens)
                        } catch { totals.isPartial = true }
                    }
                }
                if !complete || !valid { totals.isPartial = true }
            } catch { totals.isPartial = true }
        }
        return totals.result
    }

    private func logs(in context: AgentContext, since cutoff: Date) -> (urls: [URL], isPartial: Bool) {
        ResponseLogs.files(in: context.home.appendingPathComponent(".dsh/sessions"), since: cutoff,
                           descend: { level, _ in level < 3 }, include: { level, url in
                               level == 3 && url.lastPathComponent == "session.v4.jsonl.zstd"
                           })
    }

    private func isChild(_ file: URL, id: String) -> Bool? {
        var child: Bool?
        _ = try? decompress(file) { handle in
            guard let data = try handle.read(upToCount: 64 * 1024) else { return }
            let end = data.firstIndex(of: UInt8(ascii: "\n")) ?? data.endIndex
            let header = try JSONDecoder().decode(HarnessHeader.self, from: data[..<end])
            guard header.type == "session", header.id == id else { return }
            child = header.delegationDepth > 0
        }
        return child
    }

    /// Drain stdout before waiting for zstd. Closing the pipe early also allows header-only reads.
    private func decompress(_ file: URL, read: (FileHandle) throws -> Void) throws -> Bool {
        guard let zstd else { return false }
        let process = Process(), pipe = Pipe()
        process.executableURL = zstd
        process.arguments = ["-dc", "--", file.path]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            defer {
                try? pipe.fileHandleForReading.close()
                process.waitUntilExit()
            }
            try read(pipe.fileHandleForReading)
        }
        return process.terminationStatus == 0
    }
}

private struct HarnessHeader: Decodable {
    let type: String
    let id: String
    let delegationDepth: Int
}

private struct HarnessResponse: Decodable {
    struct Usage: Decodable {
        let inputTokens: Int
        let cacheReadTokens: Int?
        let cacheWriteTokens: Int?
        let outputTokens: Int
    }
    struct Payload: Decodable {
        struct Message: Decodable { let id: String }
        let message: Message
        let usage: Usage
    }
    let time: Double
    let data: Payload
}
