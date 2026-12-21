import DeckCore
import SwiftUI

enum InboxMode { case inbox, map }

struct HUDHeader: View {
    let inbox: Inbox
    @Binding var mode: InboxMode

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up").foregroundStyle(HUD.tokens)
                Text("AgentSessionBar").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                stat(inbox.attentionCount, inbox.waitingCount > 0 ? "待处理" : "待回复", HUD.wait)
                stat(inbox.unreadCount, "新完成", HUD.done)
                stat(inbox.runningCount, "在跑", HUD.run)
            }
            Picker("视图", selection: $mode) {
                Text("收件箱").tag(InboxMode.inbox)
                Text("岛屿地图").tag(InboxMode.map)
            }
            .labelsHidden().pickerStyle(.segmented)
        }
        .padding(.horizontal, 14).padding(.top, 13).padding(.bottom, 8)
    }

    private func stat(_ value: Int, _ label: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(value)").font(.system(size: 18, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(value > 0 ? color : HUD.text3)
            Text(label).font(.system(size: 11.5)).foregroundStyle(HUD.text2)
        }
        .fixedSize()
    }
}

/// Keep each agent's number visible in the footer, using two rows only on narrower panels.
struct UsageBar: View {
    let dailyUsage: [AgentUsage]
    let windows: [UsageWindow]
    let hasNote: Bool
    @Binding var expanded: Bool

    var body: some View {
        Button { expanded.toggle() } label: {
            HStack(spacing: 7) {
                Image(systemName: "chart.bar.fill").foregroundStyle(HUD.tokens)
                if expanded {
                    Text("收起用量明细")
                } else if dailyUsage.isEmpty {
                    Text("今日用量 · 暂无本机 token 记录")
                } else {
                    Text("今日").fixedSize()
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            ForEach(dailyUsage) { metric($0) }
                        }
                        .fixedSize()
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 3) {
                            let split = (dailyUsage.count + 1) / 2
                            GridRow { ForEach(dailyUsage.prefix(split)) { metric($0) } }
                            GridRow { ForEach(dailyUsage.dropFirst(split)) { metric($0) } }
                        }
                    }
                }
                Spacer(minLength: 0)
                if hasNote || dailyUsage.contains(where: { $0.tokens.isPartial }) || windows.contains(where: { $0.level != .normal }) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                Image(systemName: expanded ? "chevron.down" : "chevron.up").fontWeight(.medium)
            }
            .font(.system(size: 11)).foregroundStyle(HUD.text2)
            .padding(.horizontal, 10).padding(.vertical, 7).frame(minHeight: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(HUD.surface))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12).padding(.top, 6)
        .help(expanded ? "收起用量明细" : "查看各 agent 今日 token 消耗和 Claude 额度")
    }

    private func metric(_ item: AgentUsage) -> some View {
        HStack(spacing: 3) {
            Text(item.tool.compactName)
            Text(total(item.tokens)).fontWeight(.semibold).monospacedDigit()
                .foregroundStyle(item.tokens.isPartial ? .orange : HUD.tokens)
        }
        .lineLimit(1).minimumScaleFactor(0.85)
    }

    private func total(_ tokens: DailyTokens) -> String {
        if tokens.isPartial && tokens.responseCount == 0 { return "—" }
        return tokens.totalTokens.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
    }
}

/// Local daily tokens by agent and quota windows with reset countdowns.
struct UsageSection: View {
    let windows: [UsageWindow]
    let dailyUsage: [AgentUsage]
    let note: String?
    let missing: [Tool]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("今日用量 · 本机 tokens").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("每分钟刷新").font(.caption).foregroundStyle(HUD.text2)
                }
                if dailyUsage.isEmpty && missing.isEmpty {
                    Text("暂无可核实的本机 token 记录").font(.caption).foregroundStyle(HUD.text2)
                }
                if !dailyUsage.isEmpty {
                    ForEach(dailyUsage) { item in
                        let tokens = item.tokens
                        Divider()
                        HStack {
                            Text(item.tool.displayName).font(.system(size: 12, weight: .semibold))
                            Spacer()
                            Text(tokens.responseCount == 0 && tokens.isPartial ? "暂无可核实记录" : "\(tokens.totalTokens.formatted()) tokens")
                                .font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(tokens.isPartial ? .orange : HUD.tokens)
                        }
                        if tokens.responseCount > 0 || !tokens.isPartial {
                            HStack(alignment: .top, spacing: 12) {
                                tokenCount("输入", tokens.inputTokens)
                                Spacer(minLength: 0)
                                tokenCount("其中缓存命中", tokens.cachedInputTokens)
                                Spacer(minLength: 0)
                                tokenCount("输出", tokens.outputTokens)
                            }
                        }
                        if tokens.isPartial && tokens.responseCount > 0 {
                            Text("部分记录缺失或不可读，仅统计已读取的消耗")
                                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("包含子 agent · 缓存命中已计入输入")
                        .font(.caption).foregroundStyle(HUD.text2)
                }
                if !missing.isEmpty {
                    Text("\(missing.map(\.displayName).joined(separator: "、")) 暂无可核实记录")
                        .font(.caption).foregroundStyle(HUD.text2).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(windows) { window in
                    Divider()
                    HStack(spacing: 12) {
                        UsageRing(window: window)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(window.tool.displayName) · \(window.label)").font(.system(size: 12, weight: .semibold))
                            if let detail = window.detail { Text(detail).font(.caption).foregroundStyle(HUD.text2) }
                            Text(resetText(window, now: context.date)).font(.caption).foregroundStyle(HUD.text2)
                            if let eta = window.depletesAt {
                                Text("按最近的速度，预计 \(eta.formatted(.dateTime.weekday(.abbreviated).hour().minute())) 用完")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let note {
                    Text(note).font(.caption).foregroundStyle(HUD.text2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(HUD.surface).overlay(RoundedRectangle(cornerRadius: 12).stroke(HUD.line)))
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private func tokenCount(_ label: String, _ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).foregroundStyle(HUD.text2)
            Text(count.formatted()).monospacedDigit()
        }
        .font(.caption)
    }

    private func resetText(_ window: UsageWindow, now: Date) -> String {
        guard let resets = window.resetsAt else { return window.id == "claude.spend" ? "按月计" : "" }
        let seconds = Int(resets.timeIntervalSince(now))
        guard seconds > 0 else { return "已重置，等待新数据" }
        let (days, hours, minutes) = (seconds / 86400, seconds % 86400 / 3600, seconds % 3600 / 60)
        let left = days > 0 ? "\(days) 天 \(hours) 小时" : hours > 0 ? "\(hours) 小时 \(minutes) 分" : "\(minutes) 分钟"
        return "\(left)后重置 · \(resets.formatted(.dateTime.month(.defaultDigits).day().hour().minute()))"
    }
}

/// One usage limit as a ring: orange from 70 %, red from 90 %.
private struct UsageRing: View {
    let window: UsageWindow

    var body: some View {
        let color: Color = switch window.level {
        case .normal: HUD.quota
        case .warning: .orange
        case .critical: .red
        }
        ZStack {
            Circle().stroke(Color.white.opacity(0.09), lineWidth: 4)
            Circle().trim(from: 0, to: min(max(window.percent, 0), 100) / 100)
                .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: color.opacity(0.6), radius: 3)
            Text("\(Int(window.percent.rounded()))%").font(.system(size: 10.5, weight: .semibold).monospacedDigit())
        }
        .frame(width: 40, height: 40)
    }
}
