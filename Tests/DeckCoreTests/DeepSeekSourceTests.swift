import Foundation
import Testing
@testable import DeckCore

private extension ResponseLogFixture {
    @discardableResult
    func cache(_ id: String, ago: Int = 60, blank: Bool = false, turn: String = "null", child: Bool = false) throws -> URL {
        try write(".dsh/storages/session_projcache/sessions/\(id).json", """
            {"version":7,"record":{"identity":{"cwd":"/app","createdAt":\(millis - 86400000)},"rows":{
                "sessionListMetadata":{"val":{"blank":\(blank),"lastPromptAt":\(millis - ago * 1000)}},
                "timeContext":{"val":{"lastMessageTime":\(millis - ago * 1000)}},
                "turnBoundary":{"val":{"openTurnStartSeq":\(turn)}},"subagentTiming":{"val":{"descriptorSeen":\(child)}},
                "title":{"val":"Task"},"tokenUsage":{"val":{"totals":{"outputTokens":900000}}}}}}
            """)
    }

    func harnessLog(_ id: String, _ data: Data) throws {
        try write(".dsh/sessions/project/\(id)/session.v4.jsonl.zstd", data)
    }
}

// A single uncompressed Zstandard block, so fixtures can exercise concatenated frames without a compressor.
private func frame(_ text: String) -> Data {
    let bytes = Data(text.utf8)
    func littleEndian(_ value: Int, count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }
    return Data([0x28, 0xb5, 0x2f, 0xfd, 0xa0] + littleEndian(bytes.count, count: 4)
        + littleEndian(bytes.count * 8 + 1, count: 3)) + bytes
}

private func harnessResponse(_ id: String, at millis: Int) -> String {
    #"{"type":"assistant/message","time":\#(millis),"data":{"message":{"id":"\#(id)"},"usage":{"inputTokens":10,"cacheReadTokens":9,"cacheWriteTokens":3,"outputTokens":4,"totalTokens":999999}}}"#
}

@Test func deepSeekSourceShowsOnlyRecentMainSessionsWithoutZstd() throws {
    try withResponseLogs { f in
        let source = DeepSeekSource(isExecutable: { _ in false })
        #expect(source.sessions(in: f.context).isEmpty)
        #expect(source.usage(in: f.context) == nil)
        try f.cache("session-busy", ago: 10, turn: "3")
        try f.cache("session-idle")
        try f.cache("session-blank", blank: true)
        try f.cache("session-child", child: true)
        try f.cache("session-old", ago: 7201, turn: "2")
        try f.cache("session-future", ago: -1)
        let sessions = source.sessions(in: f.context)
        #expect(sessions.map(\.id) == ["session-busy", "session-idle"])
        #expect(sessions.first?.busy == true)
        #expect(sessions.first?.activeAt == f.now.addingTimeInterval(-10))
        #expect(sessions.last?.busy == false)
        #expect(sessions.allSatisfy { $0.host == .deepseek && $0.title == "Task" && $0.cwd == "/app" })
        #expect(source.usage(in: f.context) == DailyTokens(isPartial: true))
    }
}

@Test func deepSeekSourceMergesTurnEndWithoutAnotherMessageOrReorderingOnCacheWrites() throws {
    try withResponseLogs { f in
        let registry = AgentRegistry([DeepSeekSource(isExecutable: { _ in false })])
        var inbox = Inbox()
        let id = "session-turn"
        let key = Session.key(tool: .deepseek, nativeID: id)
        try f.cache(id, turn: "7")
        _ = inbox.merge(registry.sessions(in: f.context))
        #expect(inbox.sessions[key]?.running == true)
        #expect(inbox.sessions[key]?.updatedAt == f.now.addingTimeInterval(-60))

        let file = try f.cache(id)
        let endedAt = f.now.addingTimeInterval(-10)
        try FileManager.default.setAttributes([.modificationDate: endedAt], ofItemAtPath: file.path)
        _ = inbox.merge(registry.sessions(in: f.context))
        #expect(inbox.sessions[key]?.running == false)
        #expect(inbox.sessions[key]?.unread == true)
        #expect(inbox.sessions[key]?.updatedAt == endedAt)

        try f.cache(id)
        _ = inbox.merge(registry.sessions(in: f.context))
        #expect(inbox.sessions[key]?.updatedAt == endedAt)
    }
}

private let hasZstd = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"].contains(where: FileManager.default.isExecutableFile(atPath:))

@Test(.enabled(if: hasZstd)) func deepSeekSourceReadsMultipleFramesAndCountsChildrenOnceAcrossLocalMidnight() throws {
    try withResponseLogs { f in
        let source = DeepSeekSource()
        let midnight = Int(f.context.calendar.startOfDay(for: f.now).timeIntervalSince1970 * 1000)
        let first = harnessResponse("first", at: midnight)
        try f.cache("session-main")
        try f.cache("session-child")
        let header = frame(#"{"type":"session","id":"session-main","delegationDepth":0}"# + "\n")
        let large = #"{"type":"other","value":"\#(String(repeating: "x", count: 100_000))"}"#
        try f.harnessLog("session-main", header + frame(large + "\n" + harnessResponse("yesterday", at: midnight - 1) + "\n")
                         + frame(first + "\n" + first + "\n" + harnessResponse("future", at: f.millis)))
        let child = frame(#"{"type":"session","id":"session-child","delegationDepth":1}"# + "\n")
        try f.harnessLog("session-child", child + frame(first + "\n" + harnessResponse("child", at: f.millis - 1)))
        #expect(source.sessions(in: f.context).map(\.id) == ["session-main"])
        #expect(source.usage(in: f.context) == DailyTokens(inputTokens: 44, cachedInputTokens: 18, outputTokens: 8, responseCount: 2))
    }
}

@Test func deepSeekSourceKeepsCachedSessionsWhenLogsCannotBeDecompressed() throws {
    try withResponseLogs { f in
        let source = DeepSeekSource()
        try f.cache("session-corrupt")
        try f.harnessLog("session-corrupt", Data("corrupt".utf8))
        #expect(source.sessions(in: f.context).map(\.id) == ["session-corrupt"])
        #expect(source.usage(in: f.context) == DailyTokens(isPartial: true))
    }
}

@Test(.enabled(if: hasZstd)) func deepSeekSourceRejectsMismatchedHeadersAndKeepsValidRecords() throws {
    try withResponseLogs { f in
        let header = frame(#"{"type":"session","id":"session-good","delegationDepth":0}"# + "\n")
        try f.harnessLog("session-other", header + frame(harnessResponse("foreign", at: f.millis - 1)))
        try f.harnessLog("session-good", header + frame("broken\n" + harnessResponse("good", at: f.millis - 1)))
        #expect(DeepSeekSource().usage(in: f.context) == DailyTokens(inputTokens: 22, cachedInputTokens: 9, outputTokens: 4,
                                                                   responseCount: 1, isPartial: true))
    }
}
