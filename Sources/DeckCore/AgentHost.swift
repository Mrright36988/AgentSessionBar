/// The app showing a session, independent of the agent running in it.
public struct AgentHost: Hashable, Sendable {
    public enum Target: Hashable, Sendable {
        case cursorWindow
        case application(String)
        case none
    }

    public let displayName: String
    public let target: Target

    public init(displayName: String, target: Target) {
        self.displayName = displayName
        self.target = target
    }

    public static let cursor = AgentHost(displayName: "Cursor", target: .cursorWindow)
    public static let t3 = AgentHost(displayName: "T3 Code", target: .application("com.t3tools.t3code"))
    public static let orca = AgentHost(displayName: "Orca", target: .application("com.stablyai.orca"))
    public static let codex = AgentHost(displayName: "Codex Desktop", target: .application("com.openai.codex"))
    public static let claude = AgentHost(displayName: "Claude Desktop", target: .application("com.anthropic.claudefordesktop"))
    public static let deepseek = AgentHost(displayName: "DeepSeek Harness", target: .application("com.deepseek.dsh"))
    public static let opencode = AgentHost(displayName: "OpenCode", target: .application("ai.opencode.desktop"))
    public static let unknown = AgentHost(displayName: "未知应用", target: .none)

    /// A shared `claude-vscode` entrypoint or a matching project alone does not establish ownership.
    public static func confirmsCursor(_ tool: Tool, id: String, cwd: String, windows: [IDEWindow], hosts: HostIndex) -> Bool {
        !hosts.excludes(tool, id: id) && hosts.host(for: tool, id: id) == nil
            && windows.contains { $0.ideName == cursor.displayName && $0.contains(path: cwd) }
    }

    static func codex(originator: String) -> AgentHost? {
        switch originator {
        case "codex_vscode": .cursor
        case "T3 Code": .t3
        case "orca_desktop": .orca
        case "Codex Desktop", "codex_work_desktop": .codex
        default: nil
        }
    }
}
