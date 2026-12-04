import Foundation
import GRDB
import Testing

import SeshctlCore
@testable import SeshctlRecall

@Suite("OpenCodeAdapter")
struct OpenCodeAdapterTests {
    private typealias Message = OpenCodeFixture.Message

    @Test("name matches the SessionTool raw value")
    func name() {
        #expect(OpenCodeAdapter().name == SessionTool.openCode.rawValue)
        #expect(AdapterRegistry.defaultAdapters().contains { $0.name == "opencode" })
    }

    @Test("missing database: no entries, cursor kept")
    func missingDatabase() async throws {
        let adapter = OpenCodeAdapter(databaseURL: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/opencode.db"))
        let cursor = OpenCodeAdapter.encodeCursor(.init(messageUpdatedAt: 5, sessionUpdatedAt: 6))
        let load = try await adapter.loadWithTitles(cursor: cursor)
        #expect(load.entries.isEmpty)
        #expect(OpenCodeAdapter.decodeCursor(load.newCursor) == .init(messageUpdatedAt: 5, sessionUpdatedAt: 6))
    }

    @Test("an unreadable schema: no entries, cursor kept")
    func unknownSchema() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-\(UUID().uuidString).db")
        try await DatabaseQueue(path: url.path).write { db in
            try db.execute(sql: "CREATE TABLE session_v3 (id text PRIMARY KEY)")
        }
        let cursor = OpenCodeAdapter.encodeCursor(.init(messageUpdatedAt: 5, sessionUpdatedAt: 6))
        let load = try await OpenCodeAdapter(databaseURL: url).loadWithTitles(cursor: cursor)
        #expect(load.entries.isEmpty)
        #expect(OpenCodeAdapter.decodeCursor(load.newCursor) == .init(messageUpdatedAt: 5, sessionUpdatedAt: 6))
    }

    @Test("a corrupt cursor starts over")
    func corruptCursor() {
        #expect(OpenCodeAdapter.decodeCursor(Data("nope".utf8)) == .init())
        #expect(OpenCodeAdapter.decodeCursor(nil) == .init())
    }

    @Test("indexes user and finished assistant text, with titles")
    func indexesMessages() async throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(id: "ses_one", directory: "/repo", title: "Reaper design", updated: 120_000, messages: [
            .user("how should the reaper work", at: 100_000),
            .assistant([.reasoning("secret thoughts"), .text("use kill(pid, 0)"), .tool("bash"), .text("then reap")], at: 110_000),
            Message(type: "idle", data: ["outcome": "succeeded"], time: 110_000),
        ])
        // Still streaming, untitled, no folder.
        try fixture.addSession(id: "ses_two", directory: "", title: nil, updated: 130_000,
                               messages: OpenCodeFixture.exchange(ask: "still typing", reply: "partial", at: 130_000, completed: false))
        // A subagent's session: its "user" text is the parent agent's prompt.
        try fixture.addSession(id: "ses_child", parent: "ses_one", title: "Subtask", updated: 125_000,
                               messages: OpenCodeFixture.exchange(ask: "agent prompt", reply: "agent answer", at: 125_000))
        // An id that couldn't be reopened.
        try fixture.addSession(id: "../x", title: "Bad", updated: 126_000,
                               messages: OpenCodeFixture.exchange(ask: "bad ask", reply: "bad reply", at: 126_000))
        let load = try await OpenCodeAdapter(databaseURL: fixture.databaseURL).loadWithTitles(cursor: nil)

        let texts = load.entries.map { "\($0.sessionID):\($0.role):\($0.text)" }
        #expect(texts.sorted() == [
            "ses_one:assistant:use kill(pid, 0)\nthen reap",
            "ses_one:user:how should the reaper work",
            "ses_two:user:still typing",
        ])
        let first = try #require(load.entries.first { $0.sessionID == "ses_one" })
        #expect(first.agent == "opencode")
        #expect(first.project == "/repo")
        #expect(first.timestamp == 100)
        #expect(first.textHash == HistoryEntry.textHash(for: first.text))
        #expect(load.entries.first { $0.sessionID == "ses_two" }?.project == "OpenCode")
        #expect(load.titles == [IndexedTitle(agent: "opencode", sessionID: "ses_one", aiTitle: "Reaper design", customTitle: nil)])
        #expect(OpenCodeAdapter.decodeCursor(load.newCursor) == .init(messageUpdatedAt: 130_000, sessionUpdatedAt: 130_000))
    }

    @Test("a finished reply stored inline in the message is indexed")
    func inlineParts() async throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(id: "ses_inline", updated: 100, messages: [
            Message(type: "assistant", data: [
                "time": ["created": 1, "completed": 2],
                "content": [["type": "reasoning", "text": "hm"], ["type": "text", "text": "inline answer"]],
            ], time: 100),
        ])
        let load = try await OpenCodeAdapter(databaseURL: fixture.databaseURL).loadWithTitles(cursor: nil)
        #expect(load.entries.map(\.text) == ["inline answer"])
    }

    @Test("cursor: re-reads its own millisecond, picks up finished replies and renames")
    func incremental() async throws {
        let fixture = try OpenCodeFixture()
        let adapter = OpenCodeAdapter(databaseURL: fixture.databaseURL)
        try fixture.addSession(id: "ses_c", title: nil, updated: 100, busy: 100,
                               messages: OpenCodeFixture.exchange(ask: "q", reply: "final answer", at: 100, completed: false))
        let first = try await adapter.loadWithTitles(cursor: nil)
        #expect(first.entries.map(\.text) == ["q"])
        #expect(first.titles.isEmpty)
        #expect(OpenCodeAdapter.decodeCursor(first.newCursor) == .init(messageUpdatedAt: 100, sessionUpdatedAt: 100))

        // The reply finishes and the session gets its generated title.
        try fixture.finishReply(sessionId: "ses_c", at: 105)
        try fixture.rename(sessionId: "ses_c", title: "Reaper", at: 106)

        // "q" shares the cursor's millisecond (100), so it's read again; the
        // store's dedup drops it. The finished reply is new.
        let second = try await adapter.loadWithTitles(cursor: first.newCursor)
        #expect(second.entries.map(\.text) == ["q", "final answer"])
        #expect(second.titles.map(\.aiTitle) == ["Reaper"])

        // Nothing new: only the cursor's own millisecond is re-read.
        let third = try await adapter.loadWithTitles(cursor: second.newCursor)
        #expect(third.entries.map(\.text) == ["final answer"])
        #expect(OpenCodeAdapter.decodeCursor(third.newCursor) == OpenCodeAdapter.decodeCursor(second.newCursor))
    }

    @Test("re-reading the cursor's millisecond doesn't duplicate stored entries")
    func dedupAbsorbsOverlap() async throws {
        let fixture = try OpenCodeFixture()
        try fixture.addSession(id: "ses_c", updated: 100,
                               messages: OpenCodeFixture.exchange(ask: "the ask", reply: "the reply", at: 100))
        let adapter = OpenCodeAdapter(databaseURL: fixture.databaseURL)
        let store = VectorStore(database: try SeshctlDatabase.temporary())
        let first = try await adapter.loadWithTitles(cursor: nil)
        let inserted = try await store.insertText(entries: first.entries)
        #expect(inserted.count == 2)
        let second = try await adapter.loadWithTitles(cursor: first.newCursor)
        #expect(second.entries.count == 2)
        let again = try await store.insertText(entries: second.entries)
        #expect(again.isEmpty)
        let stored = try await store.keywordCandidates(match: "the", limit: 10)
        #expect(stored.count == 2)
    }

    @Test("resume command for a History result")
    func resumeCommand() {
        func entry(_ id: String) -> HistoryEntry {
            HistoryEntry(agent: "opencode", role: "user", sessionID: id, project: "/repo", timestamp: 0,
                         text: "t", textHash: HistoryEntry.textHash(for: "t"))
        }
        #expect(RecallStack.resumeCommand(for: entry("ses_abc")) == "opencode -s ses_abc")
        #expect(RecallStack.resumeCommand(for: entry("ses_a; rm -rf ~")) == "")
    }
}
