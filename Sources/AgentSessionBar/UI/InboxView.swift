import DeckCore
import SwiftUI

/// The list and keyboard use the same order. Live hook cards always stay visible, even on another island.
struct InboxSections {
    let waiting: [Session]
    let pending: [Session]
    let done: [Session]
    let running: [Session]
    let read: [Session]

    init(_ inbox: Inbox, island: Island? = nil) {
        let members = island.map { Set($0.members.map(\.sessionId)) }
        func includes(_ session: Session) -> Bool { members?.contains(session.id) ?? true }
        waiting = inbox.visibleSessions(in: .waiting)
        pending = inbox.pendingSessions.filter(includes).sorted {
            ($0.pendingReply?.createdAt ?? $0.updatedAt) > ($1.pendingReply?.createdAt ?? $1.updatedAt)
        }
        done = inbox.visibleSessions(in: .doneUnread).filter(includes)
        running = inbox.visibleSessions(in: .running).filter(includes)
        read = inbox.visibleSessions(in: .idle).filter(includes)
    }

    enum Row: Hashable { case session(String), readHeader }

    func rows(showRead: Bool) -> [Row] {
        var rows = (waiting + pending + done + running).map { Row.session($0.id) }
        if !read.isEmpty { rows.append(.readHeader) }
        if showRead { rows += read.map { .session($0.id) } }
        return rows
    }
}

struct InboxView: View {
    /// The menu bar window grows with its content but does not shrink back: after a long list, a short one
    /// sat in the middle of a window too tall for it. Keep one height and scroll between the header and footer.
    static let menuHeight: CGFloat = 590

    @ObservedObject var store: DeckStore
    var inPanel = false
    @State var mode: InboxMode = .inbox
    @State var showUsage = false
    @State private var islandID: String?
    @State private var showRead = false
    @State private var selectedRow: InboxSections.Row?
    @State private var expandedID: String?
    @FocusState private var listFocused: Bool

    var body: some View {
        let inbox = store.inbox
        let map = mode == .map ? WindowMap.build(windows: store.windows, inbox: inbox) : nil
        let island = map.flatMap { map in
            (map.islands + map.quiet).first { $0.id == islandID } ?? map.islands.first
        }
        let sections = InboxSections(inbox, island: island)
        let order = sections.rows(showRead: showRead)
        VStack(spacing: 0) {
            HUDHeader(inbox: inbox, mode: $mode)
            if let notice = store.notice { banner(notice) }
            ScrollViewReader { proxy in
                ZStack {
                    // A sibling focus target keeps row shortcuts out of editors, selectable text and hook buttons.
                    Color.clear.focusable().focusEffectDisabled().focused($listFocused)
                        .onKeyPress(keys: [.upArrow, .downArrow, .return, .space, .escape]) { key in
                            handle(key, order: order, proxy: proxy)
                        }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if let map, let island {
                                MapView(islands: map.islands, selection: island.id, onSelect: select)
                                    .frame(height: inPanel ? 208 : 224)
                                    .background(RoundedRectangle(cornerRadius: 14).fill(HUD.board))
                                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(HUD.line))
                                    .padding(.horizontal, 12)
                                if !map.quiet.isEmpty {
                                    QuietStrip(quiet: map.quiet, selection: island.id, onSelect: select)
                                }
                                Legend()
                            }
                            sessionList(sections, island: island)
                        }
                        .padding(.bottom, 6).id(mode)
                    }
                    .opacity(showUsage ? 0 : 1).disabled(showUsage).accessibilityHidden(showUsage)
                    if showUsage {
                        ScrollView {
                            let missing = Set(inbox.sessions.values.map(\.tool)).subtracting(store.dailyUsage.map(\.tool))
                            UsageSection(windows: store.usage, dailyUsage: store.dailyUsage, note: store.usageNote,
                                         missing: missing.sorted { $0.displayName < $1.displayName })
                        }
                    }
                }
                .onAppear { listFocused = true }
                .onChange(of: showUsage) { listFocused = true }
                .onChange(of: mode) {
                    showUsage = false
                    resetSelection()
                    proxy.scrollTo(mode, anchor: .top)
                }
                .onChange(of: order) {
                    if let selectedRow, !order.contains(selectedRow) { self.selectedRow = nil }
                    if let expandedID, !order.contains(.session(expandedID)) { self.expandedID = nil }
                }
            }
            UsageBar(dailyUsage: store.dailyUsage, windows: store.usage, hasNote: store.usageNote != nil, expanded: $showUsage)
            footer
        }
        .frame(minWidth: 380, idealWidth: 420, maxWidth: inPanel ? .infinity : 420,
               minHeight: inPanel ? nil : Self.menuHeight, maxHeight: inPanel ? .infinity : Self.menuHeight)
        .foregroundStyle(HUD.text)
        .background(HUD.ground)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func sessionList(_ sections: InboxSections, island: Island?) -> some View {
        if island == nil && store.inbox.sessions.isEmpty {
            Label("还没有发现最近的本机会话", systemImage: "tray")
                .font(.callout).foregroundStyle(HUD.text2).frame(maxWidth: .infinity).padding(.vertical, 32)
        }
        group(sections.waiting, title: "审批与提问", icon: "hand.raised", color: HUD.wait)
        if let island {
            IslandHeader(island: island) { store.jumpToWindow(island) }
            if sections.pending.isEmpty && sections.done.isEmpty && sections.running.isEmpty && sections.read.isEmpty {
                Text(island.members.isEmpty ? "这个分组还没有会话" : "这个分组的会话都在上面等你处理")
                    .font(.system(size: 11.5)).foregroundStyle(HUD.text3)
                    .padding(.horizontal, 16).padding(.top, 10)
            }
        }
        group(sections.pending, title: "待回复", icon: "bubble.left", color: HUD.wait)
        group(sections.done, title: "新完成", icon: "checkmark.circle", color: HUD.done)
        group(sections.running, title: "在跑", icon: "circle.dashed", color: HUD.run)
        if !sections.read.isEmpty {
            Button { toggle(.readHeader) } label: {
                SectionTitle(title: "已读", count: sections.read.count, icon: showRead ? "chevron.down" : "chevron.right", color: HUD.text3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selectedRow == .readHeader ? HUD.run : .clear).padding(.horizontal, 12))
            .id(InboxSections.Row.readHeader)
            if showRead { rows(sections.read) }
        }
    }

    @ViewBuilder
    private func group(_ sessions: [Session], title: String, icon: String, color: Color) -> some View {
        if !sessions.isEmpty {
            SectionTitle(title: title, count: sessions.count, icon: icon, color: color)
            rows(sessions)
        }
    }

    private func rows(_ sessions: [Session]) -> some View {
        ForEach(sessions) { session in
            let id = InboxSections.Row.session(session.id)
            SessionRow(store: store, session: session, state: store.inbox.state(of: session), cards: store.inbox.cards(for: session.id),
                       selected: selectedRow == id, expanded: expandedID == session.id) { toggle(id) }
                .id(id)
        }
    }

    private func banner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: store.canUndoRead ? "checkmark.circle" : "info.circle")
                .foregroundStyle(store.canUndoRead ? HUD.done : HUD.wait)
            Text(text).font(.system(size: 12)).lineLimit(3)
            Spacer(minLength: 0)
            if store.canUndoRead {
                Button("撤销", action: store.undoRead).buttonStyle(HUDButtonStyle())
            }
            Button(action: store.dismissNotice) { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(HUD.text3).help("关闭提示")
        }
        .padding(9).background(RoundedRectangle(cornerRadius: 9).fill(HUD.surface))
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text(showUsage ? "Esc 收起用量" : "↑↓ 选择   空格 展开   ↩ 切回   Esc 收起")
                .font(.system(size: 10.5)).foregroundStyle(HUD.text3)
            Spacer(minLength: 0)
            if !inPanel {
                Button { PanelController.shared.toggle() } label: { Label("悬浮", systemImage: "pin") }
                    .help("钉成悬浮面板")
            }
            Menu {
                Button("发测试通知") { Notifier.shared.sendTest() }
                Button("打开日志") { NSWorkspace.shared.open(Log.fileURL) }
            } label: { Text("诊断") }
            .menuStyle(.button).menuIndicator(.hidden).fixedSize()
            Button("退出") { NSApp.terminate(nil) }
        }
        .buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(HUD.text2)
        .padding(.horizontal, 16).padding(.vertical, 9)
    }

    private func handle(_ key: KeyPress, order: [InboxSections.Row], proxy: ScrollViewProxy) -> KeyPress.Result {
        guard key.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
        if key.key == .escape {
            if showUsage { showUsage = false }
            else if expandedID != nil { expandedID = nil }
            else if showRead { showRead = false; selectedRow = .readHeader }
            else { return .ignored }
            return .handled
        }
        guard !showUsage, !order.isEmpty else { return .ignored }
        if key.key == .upArrow || key.key == .downArrow {
            let down = key.key == .downArrow
            let current = selectedRow.flatMap { order.firstIndex(of: $0) } ?? (down ? -1 : order.count)
            let next = order[min(max(current + (down ? 1 : -1), 0), order.count - 1)]
            selectedRow = next
            proxy.scrollTo(next)
        } else if let selectedRow, key.phase == .down {
            if key.key == .return, case .session(let id) = selectedRow,
               let session = store.inbox.sessions[id], session.host.target != .none {
                store.jump(id)
            } else {
                toggle(selectedRow)
            }
        }
        return .handled
    }

    private func toggle(_ row: InboxSections.Row) {
        listFocused = true
        selectedRow = row
        switch row {
        case .session(let id): expandedID = expandedID == id ? nil : id
        case .readHeader: showRead.toggle()
        }
    }

    private func resetSelection() {
        listFocused = true
        selectedRow = nil
        expandedID = nil
        showRead = false
    }

    private func select(_ id: String) {
        islandID = id
        resetSelection()
        if !store.canUndoRead { store.dismissNotice() }
    }
}

private struct SectionTitle: View {
    let title: String
    let count: Int
    let icon: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).frame(width: 14)
            Text(title)
            Text("\(count)").monospacedDigit().foregroundStyle(HUD.text3)
            Spacer()
        }
        .font(.system(size: 12, weight: .semibold)).foregroundStyle(color)
        .padding(.horizontal, 16).padding(.vertical, 7)
    }
}

/// The selected group and its available activation target.
private struct IslandHeader: View {
    let island: Island
    let jump: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: island.isOther || island.host.target == .none ? "questionmark.square.dashed" : "macwindow")
                .foregroundStyle(HUD.text2)
            VStack(alignment: .leading, spacing: 2) {
                Text(island.name).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                Text(kind).font(.system(size: 11)).foregroundStyle(HUD.text2).lineLimit(1)
            }
            Spacer(minLength: 6)
            if !island.isOther && island.host.target != .none {
                Button(action: jump) { Label(island.host.jumpLabel, systemImage: "arrow.up.forward.app") }
                    .buttonStyle(HUDButtonStyle(accent: HUD.run))
                    .help(island.host.jumpHelp)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(HUD.surface).overlay(RoundedRectangle(cornerRadius: 12).stroke(HUD.line)))
        .padding(.horizontal, 12).padding(.top, 4)
    }

    private var kind: String {
        let count = "\(island.members.count) 个会话"
        if island.isOther { return "不在打开的 Cursor 窗口里 · \(count)" }
        switch island.host.target {
        case .none: return "未识别所在应用 · \(count)"
        case .application: return "应用 · \(count)"
        case .cursorWindow: return island.folders.count > 1 ? "Cursor 多根 workspace · \(count)" : "Cursor 单目录窗口 · \(count)"
        }
    }
}

/// Groups that did not make it onto the map; picking one shows its sessions below.
private struct QuietStrip: View {
    let quiet: [Island]
    let selection: String?
    let onSelect: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("还有 \(quiet.count) 个分组").font(.system(size: 11)).foregroundStyle(HUD.text3)
                ForEach(quiet) { island in
                    let busiest = [SessionState.waiting, .doneUnread, .running].first { island.count($0) > 0 } ?? .idle
                    Button { onSelect(island.id) } label: {
                        HStack(spacing: 5) {
                            Circle().fill(HUD.color(busiest)).frame(width: 5, height: 5)
                            Text(island.name).lineLimit(1)
                        }
                        .font(.system(size: 11))
                        .padding(.horizontal, 8).frame(height: 22)
                        .background(Capsule().fill(Color.white.opacity(island.id == selection ? 0.14 : 0.06)))
                        .overlay(Capsule().stroke(island.id == selection ? HUD.run.opacity(0.7) : HUD.line))
                    }
                    .buttonStyle(.plain)
                    .help(MapView.summary(island))
                }
            }
            .padding(.horizontal, 16)
        }
        .padding(.top, 8)
    }
}

private struct Legend: View {
    var body: some View {
        HStack(spacing: 12) {
            ForEach([SessionState.waiting, .running, .doneUnread, .idle], id: \.self) { state in
                HStack(spacing: 4) {
                    Beacon(state: state).scaleEffect(0.8)
                    Text(state == .waiting ? "审批 / 待回复" : state.label)
                }
            }
            Spacer()
            Text("点岛屿切换分组")
        }
        .font(.system(size: 10.5)).foregroundStyle(HUD.text3)
        .padding(.horizontal, 14).padding(.vertical, 8)
    }
}
