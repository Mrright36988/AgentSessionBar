import Foundation
import Testing
@testable import DeckCore

private let now = ISO8601DateFormatter().date(from: "2026-11-13T04:01:00Z")!
private let runtime = "Library/Application Support/orca/codex-runtime-home/home"

private func rollout(_ id: String, _ origin: String, source: String = "vscode", role: String = "user") -> String {
    #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"/project","originator":"\#(origin)","source":"\#(source)","thread_source":"\#(role)"}}"#
}

private struct Home {
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("codex-source-\(UUID())")

    func write(_ path: String, _ lines: [String], age: TimeInterval = 0) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(lines.joined(separator: "\n").utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: file.path)
    }
}

@Test func codexOnlyAcceptsKnownInteractiveOriginatorsAndUserThreads() throws {
    let file = URL(fileURLWithPath: "/fixture.jsonl")
    func parse(_ line: String) throws -> CodexThread {
        try #require(CodexRollouts.parseMeta(firstLine: Data(line.utf8), file: file))
    }
    let hosts: [String: AgentHost] = ["codex_vscode": .cursor, "T3 Code": .t3, "orca_desktop": .orca,
                                      "Codex Desktop": .codex, "codex_work_desktop": .codex]
    for (origin, host) in hosts {
        #expect(try parse(rollout("main", origin)).host == host)
        for source in ["cli", "exec", "headless", "subagent", "other"] {
            #expect(try parse(rollout("hidden", origin, source: source)).host == nil)
        }
    }
    let child = try parse(rollout("child", "T3 Code", role: "subagent"))
    #expect(child.isSubagent && !child.isFromIDE)
    #expect(child.interactiveHost(in: HostIndex()) == nil)
    #expect(try parse(rollout("hidden", "T3 Code", role: "internal")).host == nil)
    #expect(try parse(rollout("hidden", "unverified_desktop")).host == nil)
}

@Test func codexHomesOnlyUseEnabledExplicitPathsAndResolveShadowLinks() throws {
    let home = Home()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: home.url) }
    for path in [".codex/sessions", "custom/sessions", "absolute/sessions", "shadow", runtime] {
        try fm.createDirectory(at: home.url.appendingPathComponent(path), withIntermediateDirectories: true)
    }
    try fm.createSymbolicLink(at: home.url.appendingPathComponent("alias"),
                              withDestinationURL: home.url.appendingPathComponent("custom"))
    try fm.createSymbolicLink(at: home.url.appendingPathComponent("shadow/sessions"),
                              withDestinationURL: home.url.appendingPathComponent(".codex/sessions"))
    try home.write(".t3/userdata/settings.json", ["""
        {"providerInstances":{
          "default":{"driver":"codex","enabled":true},
          "custom":{"driver":"codex","enabled":true,"config":{"homePath":"~/custom"}},
          "alias":{"driver":"codex","enabled":true,"config":{"homePath":"~/alias"}},
          "absolute":{"driver":"codex","enabled":true,"config":{"homePath":"\(home.url.path)/absolute"}},
          "off":{"driver":"codex","enabled":false,"config":{"homePath":"~/disabled"}},
          "relative":{"driver":"codex","enabled":true,"config":{"homePath":"relative"}},
          "other":{"driver":"other","enabled":true,"config":{"homePath":"~/other"}}
        }}
        """])
    let homes = CodexHomes.discover(userHome: home.url, environmentHome: home.url.appendingPathComponent("shadow").path)
    let expected = [".codex", "shadow", "custom", "absolute", runtime].map { home.url.appendingPathComponent($0).path }
    #expect(homes.count == expected.count)
    #expect(Set(homes.map(\.path)) == Set(expected))
    let roots = CodexHomes.directories(in: homes)
    #expect(roots.count == 4)
    #expect(roots.first?.home.lastPathComponent == ".codex")
}

@Test func codexSourceFindsAppsWithoutLocksAndUsesTheNewestRolloutsOwnIndex() throws {
    let home = Home()
    defer { try? FileManager.default.removeItem(at: home.url) }
    let start = #"{"type":"event_msg","timestamp":"2026-11-13T04:00:00Z","payload":{"type":"task_started","turn_id":"a"}}"#
    let end = #"{"type":"event_msg","timestamp":"2026-11-13T04:00:30Z","payload":{"type":"task_complete","turn_id":"a"}}"#
    try home.write(".t3/userdata/settings.json", [#"{"providerInstances":{"personal":{"driver":"codex","enabled":true,"config":{"homePath":"~/personal"}}}}"#])
    try home.write(".codex/sessions/cursor.jsonl", [rollout("cursor", "codex_vscode"), start])
    try home.write(".codex/sessions/old.jsonl", [rollout("shared", "orca_desktop"), start, end], age: 120)
    try home.write(".codex/sessions/app.jsonl", [rollout("app", "Codex Desktop")])
    try home.write(".codex/sessions/stale.jsonl", [rollout("stale", "Codex Desktop"), start], age: 7201)
    try home.write(".codex/session_index.jsonl", [#"{"id":"shared","thread_name":"old"}"#, #"{"id":"app","thread_name":"desktop"}"#])
    try home.write("personal/sessions/new.jsonl", [rollout("shared", "T3 Code"), start], age: 10)
    try home.write("personal/session_index.jsonl", [#"{"id":"shared","thread_name":"current"}"#], age: 10)
    try home.write("personal/sessions/child.jsonl", [rollout("child", "T3 Code", role: "subagent"), start])
    try home.write("personal/archived_sessions/old.jsonl", [rollout("archived", "T3 Code"), start])
    try home.write("\(runtime)/sessions/orca.jsonl", [rollout("orca", "orca_desktop"), start, end])

    let source = CodexSource()
    let first = source.sessions(in: AgentContext(home: home.url, now: now))
    #expect(first.map(\.id).sorted() == ["app", "orca", "shared"])
    #expect(first.filter { $0.busy == true }.map(\.id) == ["shared"])
    #expect(first.first { $0.id == "app" }?.title == "desktop")
    #expect(first.first { $0.id == "app" }?.busy == nil)
    #expect(first.first { $0.id == "orca" }?.busy == false)
    let shared = try #require(first.first { $0.id == "shared" })
    #expect(shared.host == .t3 && shared.title == "current")
    #expect(shared.activeAt == now.addingTimeInterval(-60))

    try home.write("personal/sessions/new.jsonl", [rollout("shared", "T3 Code"), start, end])
    try home.write("personal/session_index.jsonl", [#"{"id":"shared","thread_name":"renamed"}"#])
    let window = IDEWindow(pid: 1, workspaceFolders: ["/project"], ideName: "Cursor")
    let next = source.sessions(in: AgentContext(home: home.url, now: now, windows: [window]))
    #expect(next.filter { $0.busy == true }.map(\.id) == ["cursor"])
    #expect(next.first { $0.id == "shared" }?.title == "renamed")
    #expect(next.first { $0.id == "shared" }?.busy == false)
}
