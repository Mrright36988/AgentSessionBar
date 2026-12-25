import DeckCore
import Foundation

/// Attention can overlap a running or finished turn, even though the inbox lists it only once.
extension Inbox {
    var runningCount: Int { sessions.values.filter { state(of: $0) == .running }.count }
    var unreadCount: Int { sessions.values.filter { state(of: $0) == .doneUnread }.count }
}

/// The app's single source of truth: the inbox, the hooks waiting on it, and the periodic disk scan.
@MainActor
final class DeckStore: ObservableObject {
    static let shared = DeckStore()
    static let socketPath = Log.directory.appendingPathComponent("hook.sock").path

    @Published private(set) var inbox = Inbox()
    @Published private(set) var usage: [UsageWindow] = []
    @Published private(set) var dailyUsage: [AgentUsage] = []
    @Published private(set) var usageNote: String?
    /// Open Cursor windows, refreshed with the disk scan; the map draws one island per window.
    @Published private(set) var windows: [IDEWindow] = []
    @Published private(set) var notice: String?
    private var readUndo: (id: String, observedAt: Date?)?
    var canUndoRead: Bool { readUndo != nil }
    private var noticeExpiry: Task<Void, Never>?
    private var replies: [UUID: PendingReply] = [:]
    private var server: HookServer?
    private let discovery = SessionDiscovery()
    private let scanner = DiskScanner()
    private let usageMonitor = UsageMonitor()

    /// A preview store shows its cards as answerable, the way a live card with a waiting hook looks.
    private let isPreview: Bool

    init() {
        isPreview = false
    }

    /// A store that is never started, holding the given state: renders the UI offscreen (`DemoData`).
    init(preview inbox: Inbox, windows: [IDEWindow], usage: [UsageWindow], dailyUsage: [AgentUsage] = []) {
        isPreview = true
        self.inbox = inbox
        self.windows = windows
        self.usage = usage
        self.dailyUsage = dailyUsage
    }

    func start() {
        let server = HookServer(path: Self.socketPath, log: { Log.write($0) }) { [weak self] envelope, reply in
            self?.receive(envelope, reply: reply)
        }
        do {
            try server.start()
            self.server = server
            Log.write("hook server listening at \(Self.socketPath)")
        } catch {
            Log.write("hook server failed to start: \(error)")
        }
        Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        usageMonitor.onChange = { [weak self] windows, tokens, note in
            self?.usage = windows
            self?.dailyUsage = tokens
            self?.usageNote = note
        }
        usageMonitor.start()
    }

    func receive(_ envelope: HookEnvelope, reply: PendingReply?) {
        guard let sessionKey = envelope.sessionKey, let host = discovery.host(for: envelope) else {
            reply?.send(nil)  // headless runs never wait on the deck and stay out of the inbox
            return
        }
        if envelope.event != "PostToolUse" {
            Log.write("hook \(envelope.tool.rawValue) \(envelope.event)")
        }
        let change = inbox.apply(envelope, sessionKey: sessionKey, host: host, at: .now)
        if let reply {
            if let card = change.opened, card.holdsReply {
                replies[card.id] = reply
                reply.onDrop { [weak self] in self?.release(card.id) }
            } else {
                reply.send(nil)
            }
        }
        publish(change)
    }

    private func publish(_ change: Inbox.Change) {
        change.closed.forEach(release)
        if let card = change.opened, let session = inbox.sessions[card.sessionId] {
            Notifier.shared.cardOpened(card, in: session, answerable: canAnswer(card.id))
        }
        for session in change.completed where session.pendingReply == nil {
            Notifier.shared.sessionDone(session, canQueue: canQueue(session))
        }
        Notifier.shared.syncDone(inbox)
    }

    /// Shows `message` until `seconds` pass or another message replaces it. A jump that worked gets a short
    /// time: by then the deck is usually behind the host app.
    func show(_ message: String, for seconds: Double = 20, undoReading session: Session? = nil) {
        readUndo = session.map { ($0.id, $0.stateObservedAt) }
        notice = message
        noticeExpiry?.cancel()
        noticeExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.dismissNotice() }
        }
    }

    func dismissNotice() {
        noticeExpiry?.cancel()
        readUndo = nil
        notice = nil
    }

    private func report(_ outcome: Jumper.Outcome) {
        switch outcome {
        case .activated(let message): show(message, for: 6)
        case .unavailable(let message): show(message)
        }
    }

    /// True while the hook behind this card is still waiting, so an answer from the deck takes effect.
    func canAnswer(_ cardId: UUID) -> Bool {
        guard let card = inbox.cards[cardId], card.holdsReply, inbox.sessions[card.sessionId]?.canAnswerHooks == true else { return false }
        return isPreview || replies[cardId] != nil
    }

    /// Answers a card from the deck; the waiting hook prints `output` and the session carries on.
    func answer(_ cardId: UUID, with output: JSONValue) {
        guard canAnswer(cardId), let card = inbox.cards[cardId], let session = inbox.sessions[card.sessionId],
              discovery.stillControls(session), let reply = replies.removeValue(forKey: cardId) else {
            if replies[cardId] != nil { release(cardId) }
            show("这个请求已失效，请回到原应用确认")
            return
        }
        reply.send(output)
        inbox.removeCard(cardId)
        Notifier.shared.withdraw(card: cardId)
    }

    func answerQuestion(_ cardId: UUID, picks: [String: [String]]) {
        guard case .question(_, let input)? = inbox.cards[cardId]?.kind else { return }
        answer(cardId, with: HookAnswer.answer(input, picks: picks))
    }

    func answerQuestion(_ cardId: UUID, option index: Int) {
        guard case .question(let questions, _)? = inbox.cards[cardId]?.kind,
              let question = questions.first, question.options.indices.contains(index) else { return }
        answerQuestion(cardId, picks: [question.text: [question.options[index].label]])
    }

    /// Even a successful activation doesn't tell us which tab the user read.
    func jump(_ sessionId: String) {
        guard let session = inbox.sessions[sessionId] else { return show("会话已不在收件箱中") }
        Task { report(await Jumper.jump(to: session)) }
    }

    /// Raises the selected group without marking any of its sessions read.
    func jumpToWindow(_ island: Island) {
        Task { report(await Jumper.jump(to: island, windows: windows)) }
    }

    func canQueue(_ session: Session) -> Bool {
        session.pendingReply == nil && inbox.state(of: session) == .doneUnread && discovery.canQueue(session, windows: windows)
    }

    func replyToCodex(_ sessionId: String, text: String) {
        guard !isPreview, let session = inbox.sessions[sessionId], canQueue(session), discovery.stillControls(session) else {
            show("会话来源或状态已变化，请在原应用中回复")
            return
        }
        Task {
            // The next prompt, not this asynchronous callback, advances the session to a new turn.
            if let error = await CodexQueue.send(text, to: session.nativeID) {
                show("回复没有发出去：\(error)")
            } else if inbox.sessions[sessionId]?.stateObservedAt == session.stateObservedAt {
                show("已发送到 Codex", for: 4)
            }
        }
    }

    func markRead(_ sessionId: String) {
        guard let session = inbox.sessions[sessionId], inbox.state(of: session) == .doneUnread else { return }
        inbox.markRead(sessionId)
        Notifier.shared.withdrawDone(sessionID: sessionId)
        show("已标为已读", for: 12, undoReading: session)
    }

    func undoRead() {
        guard let readUndo else { return }
        if inbox.restoreUnread(readUndo.id, observedAt: readUndo.observedAt) {
            dismissNotice()
        } else {
            show("会话已更新，无法撤销已读", for: 6)
        }
    }

    private func release(_ cardId: UUID) {
        replies.removeValue(forKey: cardId)?.send(nil)
        inbox.removeCard(cardId)
        Notifier.shared.withdraw(card: cardId)
    }

    private func refresh() async {
        let scan = await scanner.scan()
        if scan.windows != windows { windows = scan.windows }
        discovery.note(scan)
        let change = inbox.merge(scan)
        publish(change)
        Notifier.shared.syncPending(inbox)
    }
}
