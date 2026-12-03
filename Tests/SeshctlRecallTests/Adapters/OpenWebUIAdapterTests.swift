import Foundation
import GRDB
import Testing

import SeshctlCore
@testable import SeshctlRecall

@Suite("OpenWebUIAdapter")
struct OpenWebUIAdapterTests {
    @Test("name matches the SessionTool raw value")
    func name() {
        #expect(OpenWebUIAdapter().name == SessionTool.openWebUI.rawValue)
        #expect(AdapterRegistry.defaultAdapters().contains { $0.name == "openwebui" })
    }

    @Test("missing database: no entries, cursor kept")
    func missingDatabase() async throws {
        let adapter = OpenWebUIAdapter(databaseURL: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/webui.db"))
        let cursor = OpenWebUIAdapter.encodeCursor(.init(messageUpdatedAt: 5, chatUpdatedAt: 6))
        let load = try await adapter.loadWithTitles(cursor: cursor)
        #expect(load.entries.isEmpty)
        #expect(OpenWebUIAdapter.decodeCursor(load.newCursor) == .init(messageUpdatedAt: 5, chatUpdatedAt: 6))
    }

    @Test("indexes user and finished assistant messages, with titles")
    func indexesMessages() async throws {
        let fixture = try OpenWebUIFixture()
        try fixture.addChat(id: "chat-1", title: "Reaper design", updated: 120, workingDirectory: "/repo",
                            messages: OpenWebUIFixture.exchange(ask: "how should the reaper work", reply: "use kill(pid, 0)", at: 100))
        try fixture.addChat(id: "chat-2", title: "New Chat", updated: 130,
                            messages: OpenWebUIFixture.exchange(ask: "still typing", reply: "partial", at: 130, done: false, prefix: "s"))
        let load = try await OpenWebUIAdapter(databaseURL: fixture.databaseURL).loadWithTitles(cursor: nil)

        let texts = load.entries.map { "\($0.sessionID):\($0.role):\($0.text)" }
        #expect(texts.sorted() == [
            "chat-1:assistant:use kill(pid, 0)",
            "chat-1:user:how should the reaper work",
            "chat-2:user:still typing",
        ])
        let first = try #require(load.entries.first { $0.sessionID == "chat-1" })
        #expect(first.agent == "openwebui")
        #expect(first.project == "/repo")
        #expect(first.timestamp == 100)
        #expect(first.textHash == HistoryEntry.textHash(for: first.text))
        #expect(load.entries.first { $0.sessionID == "chat-2" }?.project == "Open WebUI")
        // The placeholder title isn't reported.
        #expect(load.titles == [IndexedTitle(agent: "openwebui", sessionID: "chat-1", aiTitle: "Reaper design", customTitle: nil)])
        #expect(OpenWebUIAdapter.decodeCursor(load.newCursor) == .init(messageUpdatedAt: 130, chatUpdatedAt: 130))
    }

    @Test("cursor: re-reads the cursor's second, picks up finished replies and renames")
    func incremental() async throws {
        let fixture = try OpenWebUIFixture()
        let adapter = OpenWebUIAdapter(databaseURL: fixture.databaseURL)
        try fixture.addChat(id: "c", title: "New Chat", updated: 100,
                            messages: OpenWebUIFixture.exchange(ask: "q", reply: "partial", at: 100, done: false))
        let first = try await adapter.loadWithTitles(cursor: nil)
        #expect(first.entries.map(\.text) == ["q"])
        #expect(first.titles.isEmpty)

        // The reply finishes and the chat gets its generated title.
        try fixture.finish(messageId: "m-a", content: "final answer", at: 105)
        try fixture.rename(chatId: "c", title: "Reaper", at: 106)

        // "q" shares the cursor's second (100), so it's read again; the
        // store's dedup drops it. The finished reply is new.
        let second = try await adapter.loadWithTitles(cursor: first.newCursor)
        #expect(second.entries.map(\.text) == ["q", "final answer"])
        #expect(second.titles.map(\.aiTitle) == ["Reaper"])

        // Nothing new: only the cursor's own second is re-read.
        let third = try await adapter.loadWithTitles(cursor: second.newCursor)
        #expect(third.entries.map(\.text) == ["final answer"])
        #expect(OpenWebUIAdapter.decodeCursor(third.newCursor) == OpenWebUIAdapter.decodeCursor(second.newCursor))
    }

    @Test("a schema it can't read: no entries, cursor kept for the next pass")
    func schemaMismatchKeepsCursor() async throws {
        let fixture = try OpenWebUIFixture()
        try fixture.addChat(id: "c", updated: 100,
                            messages: OpenWebUIFixture.exchange(ask: "q", reply: "r", at: 100))
        try await DatabaseQueue(path: fixture.databaseURL.path).write { db in
            try db.execute(sql: "ALTER TABLE chat_message RENAME TO chat_message_v2")
        }
        let cursor = OpenWebUIAdapter.encodeCursor(.init(messageUpdatedAt: 50, chatUpdatedAt: 40))
        let load = try await OpenWebUIAdapter(databaseURL: fixture.databaseURL).loadWithTitles(cursor: cursor)
        #expect(load.entries.isEmpty)
        #expect(load.titles.isEmpty)
        #expect(OpenWebUIAdapter.decodeCursor(load.newCursor) == .init(messageUpdatedAt: 50, chatUpdatedAt: 40))
    }

    @Test("a corrupt cursor starts over")
    func corruptCursor() {
        #expect(OpenWebUIAdapter.decodeCursor(Data("garbage".utf8)) == .init())
        #expect(OpenWebUIAdapter.decodeCursor(nil) == .init())
    }
}
