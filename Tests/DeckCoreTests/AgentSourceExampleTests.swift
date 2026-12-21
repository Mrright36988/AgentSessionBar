import DeckCore
import Foundation
import Testing

/// A fifth, read-only source. Replace the fixture values with a reader of your agent's local metadata.
private struct ExampleSource: AgentSource {
    let tool = Tool(rawValue: "Example")

    func sessions(in context: AgentContext) -> [SessionObservation] {
        [SessionObservation(id: "native", cwd: "/demo", title: "Example task", busy: true,
                            activeAt: context.now, host: .unknown)]
    }

    func usage(in context: AgentContext) -> DailyTokens? {
        DailyTokens(inputTokens: 100, cachedInputTokens: 40, outputTokens: 20, responseCount: 1)
    }
}

@Test func registeringAFifthSourceFeedsTheExistingInboxMapAndUsage() throws {
    let example = ExampleSource()
    let registry = AgentRegistry(AgentRegistry.standard.sources + [example])
    // A nonexistent home keeps the four built-in readers away from the developer's real data.
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("empty-home-\(UUID())")
    let context = AgentContext(home: home)
    var inbox = Inbox()
    let scan = registry.sessions(in: context)
    #expect(Set(scan.sessions.keys) == Set([.codex, .opencode, .claude, .deepseek, example.tool]))
    #expect(inbox.merge(scan).closed.isEmpty)
    let session = try #require(inbox.ordered.first)
    #expect(session.nativeID == "native" && session.displayTitle == "Example task")
    #expect(inbox.state(of: session) == .running)
    #expect(!session.canQueue && !session.canAnswerHooks)
    let group = try #require(WindowMap.build(windows: [], inbox: inbox).islands.first)
    #expect(group.host.target == .none && group.members.first?.sessionId == session.id)
    let usage = registry.usage(in: context)
    #expect(usage.map(\.tool) == [example.tool])
    #expect(usage.first?.tokens.totalTokens == 120)
    #expect(!FileManager.default.fileExists(atPath: home.path))
}
