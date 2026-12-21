import DeckCore
import Foundation

/// Hook admission is separate from read-only source registration.
@MainActor
final class SessionDiscovery {
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private var claudeLive: Set<String> = []
    private var codexThreads: [String: CodexThread] = [:]
    private var hosts = HostIndex()

    func note(_ scan: AgentScan) {
        hosts = scan.hosts
        claudeLive = Set((scan.sessions[.claude] ?? []).filter {
            $0.host == .cursor && AgentHost.confirmsCursor(.claude, id: $0.id, cwd: $0.cwd, windows: scan.windows, hosts: scan.hosts)
        }.map(\.id))
    }

    func host(for envelope: HookEnvelope) -> AgentHost? {
        guard let id = envelope.sessionId else { return nil }
        switch envelope.tool {
        case .claude:
            guard !hosts.excludes(.claude, id: id), hosts.host(for: .claude, id: id) == nil else { return nil }
            if !envelope.wait && claudeLive.contains(id) { return .cursor }
            return ClaudeRegistry.confirmsCursorHook(id: id, home: home) ? .cursor : nil
        case .codex:
            let path = envelope.payload["transcript_path"]?.string
            if let path, codexThreads[id]?.file.path != path {
                let file = URL(fileURLWithPath: path)
                guard let line = CodexRollouts.firstLine(of: file),
                      let thread = CodexRollouts.parseMeta(firstLine: line, file: file), thread.id == id else { return nil }
                codexThreads[id] = thread
            }
            let host = codexThreads[id]?.interactiveHost(in: hosts)
            if envelope.event == "SessionEnd" { codexThreads[id] = nil }
            return host
        default:
            return nil
        }
    }

    func canQueue(_ session: Session, windows: [IDEWindow]) -> Bool {
        session.canQueue && AgentHost.confirmsCursor(session.tool, id: session.nativeID, cwd: session.cwd,
                                                     windows: windows, hosts: hosts)
    }

    /// A notification can outlive its originating window or a provider switch.
    func stillControls(_ session: Session) -> Bool {
        if session.canAnswerHooks { return ClaudeRegistry.confirmsCursorHook(id: session.nativeID, home: home) }
        return session.canQueue && AgentHost.confirmsCursor(session.tool, id: session.nativeID, cwd: session.cwd,
                                                            windows: IDELocks.cursorWindows(home: home), hosts: HostIndex.load(home: home))
    }
}

/// One off-main scan shares the same clock, Cursor locks and host metadata across all sources.
actor DiskScanner {
    private let home = FileManager.default.homeDirectoryForCurrentUser

    func scan() -> AgentScan {
        let windows = IDELocks.cursorWindows(home: home)
        let context = AgentContext(home: home, windows: windows, hosts: HostIndex.load(home: home))
        return AgentRegistry.standard.sessions(in: context)
    }
}
