import Foundation

/// Stable, single-string identifiers. Registering an agent does not register a hook handler.
public struct Tool: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    public static let claude = Tool(rawValue: "claude")
    public static let codex = Tool(rawValue: "codex")
    public static let opencode = Tool(rawValue: "opencode")
    public static let deepseek = Tool(rawValue: "deepseek")

    var acceptsHooks: Bool { self == .claude || self == .codex }

    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .opencode: "OpenCode"
        case .deepseek: "DeepSeek Harness"
        default: rawValue
        }
    }

    public var compactName: String {
        switch self {
        case .claude: "Claude"
        case .deepseek: "DeepSeek"
        default: displayName
        }
    }
}

/// Per-response usage for the local calendar day. Cached input is included in input.
public struct DailyTokens: Sendable, Equatable {
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var responseCount: Int
    public var isPartial: Bool
    public var totalTokens: Int { inputTokens + outputTokens }

    public init(inputTokens: Int = 0, cachedInputTokens: Int = 0, outputTokens: Int = 0,
                responseCount: Int = 0, isPartial: Bool = false) {
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.responseCount = responseCount
        self.isPartial = isPartial
    }
}

public struct SessionObservation: Sendable, Equatable {
    public let id: String
    public let cwd: String
    public let title: String?
    public let busy: Bool?
    public let activeAt: Date?
    public let host: AgentHost
    /// Final public text for this completed turn only.
    public let resultPreview: String?
    /// Explicit start of the observed turn, even when it already ended between scans.
    public let turnStartedAt: Date?

    public init(id: String, cwd: String, title: String?, busy: Bool?, activeAt: Date?, host: AgentHost,
                resultPreview: String? = nil, turnStartedAt: Date? = nil) {
        self.id = id
        self.cwd = cwd
        self.title = title
        self.busy = busy
        self.activeAt = activeAt
        self.host = host
        self.resultPreview = resultPreview
        self.turnStartedAt = turnStartedAt
    }

    static let previewLimit = 160

    static func preview(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = text.prefix(previewLimit).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : line
    }
}

public struct AgentContext: Sendable {
    public static let recentWindow: TimeInterval = 2 * 3600

    public let home: URL
    public let now: Date
    public let calendar: Calendar
    public let windows: [IDEWindow]
    public let hosts: HostIndex

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = Date(),
                calendar: Calendar = .current, windows: [IDEWindow] = [], hosts: HostIndex = HostIndex()) {
        self.home = home
        self.now = now
        self.calendar = calendar
        self.windows = windows
        self.hosts = hosts
    }
}

/// Explicit lifecycle evidence, keyed by native ID. A missing observation on its own proves neither.
public struct SessionBatch: Sendable {
    public let sessions: [SessionObservation]
    /// Archived or otherwise withdrawn by the source.
    public let retired: Set<String>
    /// The process is gone. Keep metadata but do not report a successful turn completion.
    public let stopped: Set<String>

    public init(sessions: [SessionObservation] = [], retired: Set<String> = [], stopped: Set<String> = []) {
        self.sessions = sessions
        self.retired = retired
        self.stopped = stopped
    }
}

/// Synchronous, read-only local readers. The app calls these off the main actor.
public protocol AgentSource: Sendable {
    var tool: Tool { get }
    func sessions(in context: AgentContext) -> [SessionObservation]
    func sessionBatch(in context: AgentContext) -> SessionBatch
    func usage(in context: AgentContext) -> DailyTokens?
}

public extension AgentSource {
    func sessionBatch(in context: AgentContext) -> SessionBatch { SessionBatch(sessions: sessions(in: context)) }
}

public struct AgentUsage: Identifiable, Equatable, Sendable {
    public let tool: Tool
    public let tokens: DailyTokens
    public var id: Tool { tool }

    public init(tool: Tool, tokens: DailyTokens) {
        self.tool = tool
        self.tokens = tokens
    }
}

public struct AgentScan: Sendable {
    public let now: Date
    public let windows: [IDEWindow]
    public let hosts: HostIndex
    public var sessions: [Tool: [SessionObservation]] { batches.mapValues(\.sessions) }
    let batches: [Tool: SessionBatch]
    let liveHosts: [Tool: AgentHost]
}

public struct AgentRegistry: Sendable {
    /// Live registries report a session's disappearance immediately. Logs use the recency window.
    public static let standard = AgentRegistry([
        CodexSource(), OpenCodeSource(), ClaudeSource(), DeepSeekSource(),
    ], liveHosts: [.claude: .cursor])

    public let sources: [any AgentSource]
    private let liveHosts: [Tool: AgentHost]

    public init(_ sources: [any AgentSource], liveHosts: [Tool: AgentHost] = [:]) {
        self.sources = sources
        self.liveHosts = liveHosts
    }

    public func sessions(in context: AgentContext) -> AgentScan {
        var batches: [Tool: SessionBatch] = [:]
        for source in sources { batches[source.tool] = source.sessionBatch(in: context) }
        return AgentScan(now: context.now, windows: context.windows, hosts: context.hosts, batches: batches, liveHosts: liveHosts)
    }

    public func usage(in context: AgentContext) -> [AgentUsage] {
        sources.compactMap { source in
            source.usage(in: context).map { AgentUsage(tool: source.tool, tokens: $0) }
        }
    }
}
