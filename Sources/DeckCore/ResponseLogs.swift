import Foundation

/// The Claude and Harness logs contain large messages. Keep only one line and the response IDs in memory.
enum ResponseLogs {
    struct Header: Decodable { let type: String }

    static func lines(in handle: FileHandle, completeOnly: Bool = false, consume: (Data) -> Void) throws {
        var line = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            var start = chunk.startIndex
            while let end = chunk[start...].firstIndex(of: UInt8(ascii: "\n")) {
                line.append(chunk[start..<end])
                consume(line)
                line.removeAll(keepingCapacity: true)
                start = end + 1
            }
            line.append(chunk[start...])
        }
        if !completeOnly, !line.isEmpty { consume(line) }
    }

    /// Restrict traversal to the directories each client uses, before descending into their contents.
    static func files(in root: URL, since cutoff: Date? = nil, descend: (Int, URL) -> Bool,
                      include: (Int, URL) -> Bool) -> (urls: [URL], isPartial: Bool) {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &directory) else { return ([], false) }
        var partial = false
        var urls: [URL] = []
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey]
        guard directory.boolValue, let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
            options: .skipsHiddenFiles, errorHandler: { _, _ in partial = true; return true }) else { return ([], true) }
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: keys) else { partial = true; continue }
            if values.isDirectory == true {
                if !descend(walker.level, url) { walker.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true, include(walker.level, url) else { continue }
            if let cutoff {
                guard let modified = values.contentModificationDate else { partial = true; continue }
                if modified < cutoff { continue }
            }
            urls.append(url)
        }
        return (urls, partial)
    }
}

struct DailyResponses {
    private struct ID: Hashable {
        let message: String
        let request: String?
    }

    let day: Range<Date>
    private var seen: Set<ID> = []
    private var tokens = DailyTokens()
    var isPartial = false

    init(_ context: AgentContext) {
        day = context.calendar.startOfDay(for: context.now)..<context.now
    }

    var result: DailyTokens? {
        guard tokens.responseCount > 0 || isPartial else { return nil }
        var result = tokens
        result.isPartial = isPartial
        return result
    }

    mutating func add(message: String, request: String? = nil, input: Int, read: Int, write: Int, output: Int) {
        let id = ID(message: message, request: request)
        guard !seen.contains(id) else { return }
        // The four counts are disjoint. Validate the total before adding any part of this response.
        var remaining = Int.max - tokens.totalTokens
        for count in [input, read, write, output] {
            guard count >= 0, count <= remaining else { isPartial = true; return }
            remaining -= count
        }
        guard input + read + write + output > 0 else { return } // synthetic errors
        guard !message.isEmpty else { isPartial = true; return }
        seen.insert(id)
        tokens.inputTokens += input + read + write
        tokens.cachedInputTokens += read
        tokens.outputTokens += output
        tokens.responseCount += 1
    }
}
