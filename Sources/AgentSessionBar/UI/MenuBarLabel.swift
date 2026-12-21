import DeckCore
import SwiftUI

struct MenuBarLabel: View {
    @ObservedObject var store: DeckStore

    var body: some View {
        let inbox = store.inbox
        let attention = inbox.attentionCount
        let unread = inbox.unreadCount
        let running = inbox.runningCount
        HStack(spacing: 3) {
            if attention > 0 {
                Image(systemName: "exclamationmark.bubble.fill")
                Text(unread > 0 ? "\(attention) · ✓\(unread)" : "\(attention)")
            } else if unread > 0 {
                Image(systemName: "checkmark.circle.fill")
                Text("\(unread)")
            } else {
                Image(systemName: "square.stack.3d.up")
                if running > 0 { Text("\(running)") }
            }
            if store.usage.contains(where: { $0.level == .critical }) {
                Image(systemName: "exclamationmark.triangle.fill")
            }
        }
        .accessibilityLabel("AgentSessionBar，\(attention) 待处理，\(unread) 新完成，\(running) 在跑")
    }
}
