import Foundation
import Testing
@testable import DeckCore

extension SQLiteFixture {
    func createT3(_ rows: String) throws {
        try create(t3, """
            CREATE TABLE orchestration_v2_projection_threads(
                thread_id TEXT PRIMARY KEY, title TEXT, active_provider_thread_id TEXT,
                archived_at TEXT, deleted_at TEXT, payload_json TEXT);
            CREATE TABLE orchestration_v2_projection_provider_threads(
                provider_thread_id TEXT PRIMARY KEY, thread_id TEXT, driver TEXT, payload_json TEXT);
            \(rows)
            """)
    }

    func createOrca(_ rows: String) throws {
        try create(orca, """
            CREATE TABLE agent_session_records(session_id TEXT PRIMARY KEY, record_json TEXT);
            INSERT INTO agent_session_records VALUES \(rows);
            """)
    }
}

@Test func hostIndexScopesNativeIDsAndRejectsDelegatedOrRetiredThreads() throws {
    try withSQLiteFixture { f in
        try f.createT3("""
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('main', 'Codex title', 'p', NULL, NULL, '{}'),
                ('other', 'Claude title', NULL, NULL, NULL, '{}'),
                ('thread:delegated-task:one', 'Delegated', 'd', NULL, NULL, '{}'),
                ('child', 'Child', 's', NULL, NULL, '{"lineage":{"relationshipToParent":"subagent"}}'),
                ('archived', 'Old', 'a', 'past', NULL, '{}'),
                ('deleted', 'Deleted', 'x', NULL, 'past', '{}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('bad', 'main', 'codex', '{broken'),
                ('p', 'main', 'codex', '{"nativeThreadRef":{"nativeId":"same"}}'),
                ('c', 'other', 'claudeAgent', '{"nativeThreadRef":{"nativeId":"same"}}'),
                ('old', 'main', 'opencode', '{"nativeThreadRef":{"nativeId":"same"}}'),
                ('d', 'thread:delegated-task:one', 'opencode', '{"nativeThreadRef":{"nativeId":"delegated"}}'),
                ('s', 'child', 'opencode', '{"nativeThreadRef":{"nativeId":"child"}}'),
                ('a', 'archived', 'opencode', '{"nativeThreadRef":{"nativeId":"archived"}}'),
                ('x', 'deleted', 'opencode', '{"nativeThreadRef":{"nativeId":"deleted"}}');
            """)
        let index = HostIndex.load(home: f.home)
        #expect(index.host(for: .codex, id: "same") == .t3)
        #expect(index.title(for: .codex, id: "same") == "Codex title")
        #expect(index.title(for: .claude, id: "same") == "Claude title")
        for id in ["same", "delegated", "child", "archived", "deleted"] {
            #expect(index.excludes(.opencode, id: id))
            #expect(index.host(for: .opencode, id: id) == nil)
            #expect(index.title(for: .opencode, id: id) == nil)
            #expect(!index.excludes(.codex, id: id))
        }
        #expect(index.host(for: .deepseek, id: "same") == nil)
        #expect(!index.excludes(.deepseek, id: "same"))
    }
}

@Test func hostIndexUsesOrcaProvenOrLastMatchingHandleAcrossResumes() throws {
    try withSQLiteFixture { f in
        try f.createOrca("""
            ('invalid', '{not-json'),
            ('first', '{"provider":"opencode","conversationName":"Restored","lease":{"provenHandleLinkId":"b"},
                "providerHandleChain":[
                    {"linkId":"a","handle":{"agent":"opencode","nativeId":"before"}},
                    {"linkId":"b","handle":{"agent":"opencode","nativeId":"active"}},
                    {"linkId":"c","handle":{"agent":"opencode","nativeId":"unproven"}}]}'),
            ('second', '{"provider":"codex","providerHandleChain":[
                    {"handle":{"agent":"opencode","nativeId":"foreign"}},
                    {"handle":{"agent":"codex","nativeId":"retired"}},
                    {"handle":{"agent":"codex","nativeId":"resumed"}},
                    {"handle":{"agent":"codex","nativeId":"resumed"}}]}')
            """)
        let index = HostIndex.load(home: f.home)
        #expect(index.host(for: .opencode, id: "active") == .orca)
        #expect(index.title(for: .opencode, id: "active") == "Restored")
        #expect(index.excludes(.opencode, id: "before"))
        #expect(index.excludes(.opencode, id: "unproven"))
        #expect(index.host(for: .opencode, id: "foreign") == nil)
        #expect(index.excludes(.codex, id: "retired"))
        #expect(index.host(for: .codex, id: "resumed") == .orca)
        #expect(!index.excludes(.codex, id: "resumed"))
    }
}

@Test func hostIndexPrefersCurrentClaimsButDisablesAmbiguousJumps() throws {
    try withSQLiteFixture { f in
        try f.createT3("""
            INSERT INTO orchestration_v2_projection_threads VALUES ('main', 'T3', 'p', NULL, NULL, '{}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('p', 'main', 'opencode', '{"nativeThreadRef":{"nativeId":"conflict"}}'),
                ('old', 'main', 'opencode', '{"nativeThreadRef":{"nativeId":"moved"}}');
            """)
        try f.createOrca("""
            ('one', '{"provider":"opencode","conversationName":"Orca","providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"conflict"}}]}'),
            ('two', '{"provider":"opencode","providerHandleChain":[{"handle":{"agent":"opencode","nativeId":"moved"}}]}')
            """)
        let index = HostIndex.load(home: f.home)
        #expect(index.host(for: .opencode, id: "conflict") == .unknown)
        #expect(index.title(for: .opencode, id: "conflict") == nil)
        #expect(index.host(for: .opencode, id: "moved") == .orca)
        #expect(!index.excludes(.opencode, id: "moved"))
    }
}
