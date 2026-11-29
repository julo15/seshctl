import Foundation
import GRDB
import Testing

@testable import SeshctlCore

/// Builds an Open WebUI desktop data folder with a `webui.db` holding the
/// subset of the real schema (server 0.13.5) that seshctl reads.
struct OpenWebUIFixture {
    let root: URL
    var databaseURL: URL { OpenWebUI.databaseURL(appSupportRoot: root) }

    struct Message {
        var id: String
        var role: String
        var parent: String? = nil
        var content: String
        var model: String? = nil
        var done: Bool? = nil
        var created: Int64
        var updated: Int64? = nil
    }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("owui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("data"), withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: databaseURL.path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: """
                CREATE TABLE chat (id VARCHAR NOT NULL PRIMARY KEY, user_id VARCHAR, title TEXT,
                    created_at BIGINT, updated_at BIGINT, archived BOOLEAN, chat JSON,
                    last_read_at BIGINT, current_message_id TEXT);
                CREATE TABLE chat_message (id TEXT NOT NULL PRIMARY KEY, chat_id TEXT NOT NULL,
                    role TEXT NOT NULL, parent_id TEXT, content JSON, model_id TEXT, done BOOLEAN,
                    created_at BIGINT, updated_at BIGINT);
                """)
        }
    }

    func addChat(
        id: String, title: String? = "Chat", created: Int64 = 1_000, updated: Int64,
        archived: Bool = false, lastRead: Int64? = nil, models: [String] = ["gpt-oss:20b"],
        workingDirectory: String? = nil, chatJSON: String? = nil,
        messages: [Message] = [], current: String? = nil,
        prefixedIds: Bool = true
    ) throws {
        let queue = try DatabaseQueue(path: databaseURL.path)
        var chat: [String: Any] = ["id": id, "models": models]
        if let workingDirectory { chat["working_directory"] = workingDirectory }
        let json = try chatJSON ?? String(data: JSONSerialization.data(withJSONObject: chat), encoding: .utf8)!
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO chat (id, user_id, title, created_at, updated_at, archived, chat, last_read_at, current_message_id)
                VALUES (?, 'u', ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id, title, created, updated, archived, json, lastRead, current ?? messages.last?.id])
            for m in messages {
                let content = String(
                    data: try JSONSerialization.data(withJSONObject: m.content, options: [.fragmentsAllowed]),
                    encoding: .utf8)!
                try db.execute(sql: """
                    INSERT INTO chat_message (id, chat_id, role, parent_id, content, model_id, done, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [prefixedIds ? "\(id)-\(m.id)" : m.id, id, m.role, m.parent, content,
                                    m.model, m.done, m.created, m.updated ?? m.created])
            }
        }
    }

    /// Finish a streaming reply, as Open WebUI does when the stream ends.
    func finish(messageId: String, content: String, at time: Int64) throws {
        let json = String(data: try JSONSerialization.data(withJSONObject: content, options: [.fragmentsAllowed]), encoding: .utf8)!
        try DatabaseQueue(path: databaseURL.path).write { db in
            try db.execute(sql: "UPDATE chat_message SET content = ?, done = 1, updated_at = ? WHERE id = ? OR id = chat_id || '-' || ?",
                           arguments: [json, time, messageId, messageId])
        }
    }

    func rename(chatId: String, title: String, at time: Int64) throws {
        try DatabaseQueue(path: databaseURL.path).write { db in
            try db.execute(sql: "UPDATE chat SET title = ?, updated_at = ? WHERE id = ?", arguments: [title, time, chatId])
        }
    }

    // Real databases store `chat_message.id` as `<chat id>-<message id>`
    // while `parent_id` and `current_message_id` hold the bare id;
    // `prefixedIds: false` writes the bare form some versions may use.

    /// One finished exchange: a user ask and an assistant reply.
    static func exchange(ask: String, reply: String, at time: Int64, done: Bool = true, prefix: String = "m") -> [Message] {
        [
            Message(id: "\(prefix)-u", role: "user", content: ask, created: time),
            Message(id: "\(prefix)-a", role: "assistant", parent: "\(prefix)-u", content: reply,
                    model: "gemma3:12b", done: done, created: time, updated: time),
        ]
    }
}

@Suite("OpenWebUI")
struct OpenWebUITests {
    // MARK: - Registry

    @Test("messageText reads JSON strings, text parts and plain text")
    func messageText() {
        #expect(OpenWebUI.messageText(fromContent: "\"hello\\nthere\"") == "hello\nthere")
        #expect(OpenWebUI.messageText(fromContent: #"[{"type":"text","text":"a"},{"type":"image_url","image_url":{}},{"type":"text","text":"b"}]"#) == "a\nb")
        #expect(OpenWebUI.messageText(fromContent: "not json") == "not json")
        #expect(OpenWebUI.messageText(fromContent: "\"  \"") == nil)
        #expect(OpenWebUI.messageText(fromContent: nil) == nil)
        #expect(OpenWebUI.messageText(fromContent: "{}") == nil)
    }

    @Test("date normalises seconds, milliseconds and nanoseconds")
    func dateNormalisation() {
        let seconds: Int64 = 1_795_959_797
        #expect(OpenWebUI.date(fromEpoch: seconds).timeIntervalSince1970 == 1_795_959_797)
        #expect(abs(OpenWebUI.date(fromEpoch: seconds * 1000).timeIntervalSince1970 - 1_795_959_797) < 1)
        #expect(abs(OpenWebUI.date(fromEpoch: seconds * 1_000_000_000).timeIntervalSince1970 - 1_795_959_797) < 1)
    }

    @Test("chatURL uses the configured port and rejects ids that can't go in a URL")
    func chatURL() throws {
        let fixture = try OpenWebUIFixture()
        let id = "abf8c785-3225-4438-8df2-087c6199e479"
        #expect(OpenWebUI.chatURL(chatId: id, appSupportRoot: fixture.root)?.absoluteString
                == "http://127.0.0.1:8080/c/\(id)")
        try #"{"localServer":{"port":3123}}"#.write(
            to: fixture.root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        #expect(OpenWebUI.chatURL(chatId: id, appSupportRoot: fixture.root)?.absoluteString
                == "http://127.0.0.1:3123/c/\(id)")
        try #"{"localServer":{"port":99999}}"#.write(
            to: fixture.root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        #expect(OpenWebUI.baseURL(appSupportRoot: fixture.root).port == 8080)
        #expect(OpenWebUI.chatURL(chatId: "../admin", appSupportRoot: fixture.root) == nil)
        #expect(OpenWebUI.chatURL(chatId: "a?b", appSupportRoot: fixture.root) == nil)
        #expect(OpenWebUI.chatURL(chatId: "", appSupportRoot: fixture.root) == nil)
        #expect(OpenWebUI.chatURL(chatId: String(repeating: "a", count: 65), appSupportRoot: fixture.root) == nil)
    }

    @Test("chatDeepLink builds openwebui://c/<id> and rejects ids that can't go in a URL")
    func chatDeepLink() {
        let id = "abf8c785-3225-4438-8df2-087c6199e479"
        #expect(OpenWebUI.chatDeepLink(chatId: id)?.absoluteString == "openwebui://c/\(id)")
        #expect(OpenWebUI.openAppDeepLink.absoluteString == "openwebui://open")
        #expect(OpenWebUI.chatDeepLink(chatId: "../admin") == nil)
        #expect(OpenWebUI.chatDeepLink(chatId: "a?b") == nil)
        #expect(OpenWebUI.chatDeepLink(chatId: "") == nil)
        #expect(OpenWebUI.chatDeepLink(chatId: String(repeating: "a", count: 65)) == nil)
    }

    @Test("status: working while streaming, idle for an hour, then completed")
    func sessionStatus() {
        let now = Date(timeIntervalSince1970: 100_000)
        func chat(ago: TimeInterval, generating: Bool = false) -> OpenWebUIChat {
            OpenWebUIChat(id: "c", createdAt: now, updatedAt: now.addingTimeInterval(-ago), isGenerating: generating)
        }
        #expect(chat(ago: 5, generating: true).sessionStatus(now: now) == .working)
        #expect(chat(ago: 11 * 60, generating: true).sessionStatus(now: now) == .idle)
        #expect(chat(ago: 59 * 60).sessionStatus(now: now) == .idle)
        #expect(chat(ago: 61 * 60).sessionStatus(now: now) == .completed)
        #expect(chat(ago: 2 * 3600, generating: true).sessionStatus(now: now) == .completed)
    }

    @Test("displayTitle drops the New Chat placeholder and blanks")
    func displayTitle() {
        func title(_ t: String?) -> String? {
            OpenWebUIChat(id: "c", title: t, createdAt: Date(), updatedAt: Date()).displayTitle
        }
        #expect(title("Fix the reaper") == "Fix the reaper")
        #expect(title("New Chat") == nil)
        #expect(title("   ") == nil)
        #expect(title(nil) == nil)
    }

    @Test("sessionDirectory falls back to the app name")
    func sessionDirectory() {
        #expect(OpenWebUIChat(id: "c", workingDirectory: "/repo", createdAt: Date(), updatedAt: Date()).sessionDirectory == "/repo")
        #expect(OpenWebUIChat(id: "c", workingDirectory: "", createdAt: Date(), updatedAt: Date()).sessionDirectory == "Open WebUI")
        #expect(OpenWebUIChat(id: "c", createdAt: Date(), updatedAt: Date()).sessionDirectory == "Open WebUI")
    }

    // MARK: - Reader

    @Test("reader returns nil when the database doesn't exist")
    func readerMissingDatabase() {
        let reader = OpenWebUIChatReader(appSupportRoot: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)"))
        #expect(reader.chats() == nil)
    }

    @Test("reader takes ask, reply and model from the current branch")
    func readerCurrentBranch() throws {
        let fixture = try OpenWebUIFixture()
        let now: Int64 = 2_000_000_000
        // Two replies to the same ask (regenerated); the current one is a2.
        try fixture.addChat(
            id: "chat-1", title: "Reaper design", created: now - 100, updated: now - 10, lastRead: now - 20,
            workingDirectory: "/Users/me/repo",
            messages: [
                .init(id: "u", role: "user", content: "how should the reaper work", created: now - 100),
                .init(id: "a1", role: "assistant", parent: "u", content: "old answer", model: "llama3", done: true, created: now - 90),
                .init(id: "a2", role: "assistant", parent: "u", content: "new answer", model: "gemma3:12b", done: true, created: now - 10),
            ],
            current: "a2")
        let chats = try #require(OpenWebUIChatReader(databaseURL: fixture.databaseURL)
            .chats(now: Date(timeIntervalSince1970: TimeInterval(now))))
        let chat = try #require(chats.first)
        #expect(chats.count == 1)
        #expect(chat.id == "chat-1")
        #expect(chat.title == "Reaper design")
        #expect(chat.lastAsk == "how should the reaper work")
        #expect(chat.lastReply == "new answer")
        #expect(chat.model == "gemma3:12b")
        #expect(chat.workingDirectory == "/Users/me/repo")
        #expect(chat.isGenerating == false)
        #expect(chat.updatedAt.timeIntervalSince1970 == TimeInterval(now - 10))
        #expect(chat.createdAt.timeIntervalSince1970 == TimeInterval(now - 100))
        #expect(chat.lastReadAt?.timeIntervalSince1970 == TimeInterval(now - 20))
    }

    @Test("reader takes the activity time from the reply when the chat row lags it")
    func readerActivityTime() throws {
        let fixture = try OpenWebUIFixture()
        let now: Int64 = 2_000_000_000
        // Open WebUI saves the chat when the ask is sent; the reply lands later.
        try fixture.addChat(id: "lagging", updated: now - 100,
                            messages: OpenWebUIFixture.exchange(ask: "q", reply: "r", at: now - 5))
        try fixture.addChat(id: "newer-row", updated: now - 50)
        let chats = try #require(OpenWebUIChatReader(databaseURL: fixture.databaseURL)
            .chats(now: Date(timeIntervalSince1970: TimeInterval(now))))
        #expect(chats.map(\.id) == ["lagging", "newer-row"])
        #expect(chats.first?.updatedAt.timeIntervalSince1970 == TimeInterval(now - 5))
    }

    @Test("reader joins messages stored under bare ids too")
    func readerBareIds() throws {
        let fixture = try OpenWebUIFixture()
        let now: Int64 = 2_000_000_000
        try fixture.addChat(id: "bare", updated: now - 1,
                            messages: OpenWebUIFixture.exchange(ask: "q", reply: "r", at: now - 1),
                            prefixedIds: false)
        let chat = try #require(OpenWebUIChatReader(databaseURL: fixture.databaseURL)
            .chats(now: Date(timeIntervalSince1970: TimeInterval(now)))?.first)
        #expect(chat.lastAsk == "q")
        #expect(chat.lastReply == "r")
    }

    @Test("reader: streaming reply, user-leaf chat, empty chat and malformed chat JSON")
    func readerEdgeShapes() throws {
        let fixture = try OpenWebUIFixture()
        let now: Int64 = 2_000_000_000
        try fixture.addChat(id: "streaming", updated: now - 1,
                            messages: OpenWebUIFixture.exchange(ask: "q", reply: "partial", at: now - 1, done: false))
        try fixture.addChat(id: "asked", updated: now - 2,
                            messages: [.init(id: "x-u", role: "user", content: "pending?", created: now - 2)])
        try fixture.addChat(id: "empty", title: "New Chat", updated: now - 3, models: [])
        try fixture.addChat(id: "badjson", updated: now - 4, chatJSON: "{not json")
        let chats = try #require(OpenWebUIChatReader(databaseURL: fixture.databaseURL)
            .chats(now: Date(timeIntervalSince1970: TimeInterval(now))))
        let byId = Dictionary(uniqueKeysWithValues: chats.map { ($0.id, $0) })
        #expect(chats.map(\.id) == ["streaming", "asked", "empty", "badjson"])
        #expect(byId["streaming"]?.isGenerating == true)
        #expect(byId["streaming"]?.lastReply == "partial")
        #expect(byId["asked"]?.lastAsk == "pending?")
        #expect(byId["asked"]?.lastReply == nil)
        #expect(byId["asked"]?.isGenerating == false)
        #expect(byId["empty"]?.lastAsk == nil)
        #expect(byId["empty"]?.model == nil)
        #expect(byId["badjson"]?.model == nil)
        #expect(byId["badjson"]?.workingDirectory == nil)
    }

    @Test("reader skips archived chats, chats outside the window and invalid ids")
    func readerFilters() throws {
        let fixture = try OpenWebUIFixture()
        let now: Int64 = 2_000_000_000
        try fixture.addChat(id: "recent", updated: now - 60)
        try fixture.addChat(id: "archived", updated: now - 60, archived: true)
        try fixture.addChat(id: "old", updated: now - 15 * 24 * 3600)
        try fixture.addChat(id: "bad/id", updated: now - 60)
        let chats = try #require(OpenWebUIChatReader(databaseURL: fixture.databaseURL)
            .chats(now: Date(timeIntervalSince1970: TimeInterval(now))))
        #expect(chats.map(\.id) == ["recent"])
    }

    @Test("reader: an unreadable database returns nil, even after a good read")
    func readerFailedRead() throws {
        let fixture = try OpenWebUIFixture()
        let now: Int64 = 2_000_000_000
        try fixture.addChat(id: "first", updated: now - 1)
        let reader = OpenWebUIChatReader(databaseURL: fixture.databaseURL)
        let at = Date(timeIntervalSince1970: TimeInterval(now))
        #expect(reader.chats(now: at)?.map(\.id) == ["first"])

        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: fixture.databaseURL.path + suffix)
        }
        try Data("not a database".utf8).write(to: fixture.databaseURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: fixture.databaseURL.path)
        #expect(reader.chats(now: at) == nil)
        #expect(reader.chats(now: at) == nil)
    }

    @Test("reader: a database without Open WebUI's tables returns nil")
    func readerWrongSchema() throws {
        let fixture = try OpenWebUIFixture()
        try DatabaseQueue(path: fixture.databaseURL.path).write { db in
            try db.execute(sql: "DROP TABLE chat_message")
        }
        #expect(OpenWebUIChatReader(databaseURL: fixture.databaseURL).chats() == nil)
    }

    @Test("reader: a bad port in config.json falls back to 8080")
    func badPortConfig() throws {
        let fixture = try OpenWebUIFixture()
        for body in ["not json", #"{"localServer":{"port":"8081"}}"#, #"{"localServer":{}}"#, #"{"localServer":{"port":0}}"#] {
            try body.write(to: fixture.root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
            #expect(OpenWebUI.baseURL(appSupportRoot: fixture.root).port == 8080)
        }
    }

    @Test("reader honours its limit, newest first")
    func readerLimit() throws {
        let fixture = try OpenWebUIFixture()
        let now: Int64 = 2_000_000_000
        for i in 0..<5 { try fixture.addChat(id: "c\(i)", updated: now - Int64(i)) }
        let chats = try #require(OpenWebUIChatReader(databaseURL: fixture.databaseURL, limit: 3)
            .chats(now: Date(timeIntervalSince1970: TimeInterval(now))))
        #expect(chats.map(\.id) == ["c0", "c1", "c2"])
    }

    @Test("reader re-reads only when the database files change")
    func readerCaching() throws {
        let fixture = try OpenWebUIFixture()
        let now: Int64 = 2_000_000_000
        let at = Date(timeIntervalSince1970: TimeInterval(now))
        try fixture.addChat(id: "first", updated: now - 1)
        let reader = OpenWebUIChatReader(databaseURL: fixture.databaseURL)
        #expect(reader.chats(now: at)?.map(\.id) == ["first"])

        // Pin both files' mtimes, write, then pin them back: an unchanged
        // signature must return the cached chats.
        let paths = [fixture.databaseURL.path, fixture.databaseURL.path + "-wal"]
        func pin(_ date: Date) throws {
            for path in paths where FileManager.default.fileExists(atPath: path) {
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
            }
        }
        let pinned = Date(timeIntervalSince1970: 1_500_000_000)
        try pin(pinned)
        #expect(reader.chats(now: at)?.map(\.id) == ["first"])
        try fixture.addChat(id: "second", updated: now)
        try pin(pinned)
        #expect(reader.chats(now: at)?.map(\.id) == ["first"])

        // A changed mtime triggers a read.
        try pin(Date(timeIntervalSince1970: 1_600_000_000))
        #expect(reader.chats(now: at)?.map(\.id) == ["second", "first"])
    }

    // MARK: - Port probe

    @Test("LocalPortProbe sees a listening loopback port, not a closed one")
    func portProbe() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(bound == 0)
        #expect(listen(fd, 1) == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = Int(UInt16(bigEndian: address.sin_port))
        #expect(LocalPortProbe.isOpen(port: port))

        close(fd)
        #expect(!LocalPortProbe.isOpen(port: port))
        #expect(!LocalPortProbe.isOpen(port: 0))
        #expect(!LocalPortProbe.isOpen(port: 70_000))
    }

    // MARK: - Sync into sessions

    private func chat(
        _ id: String, updated: TimeInterval, title: String? = "T", ask: String? = "q", reply: String? = "r",
        lastRead: TimeInterval? = nil, generating: Bool = false
    ) -> OpenWebUIChat {
        OpenWebUIChat(
            id: id, title: title, model: "gemma3:12b", createdAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: updated),
            lastReadAt: lastRead.map(Date.init(timeIntervalSince1970:)),
            lastAsk: ask, lastReply: reply, isGenerating: generating)
    }

    private func rows(_ db: SeshctlDatabase) throws -> [Session] {
        try db.listSessions(limit: 100, tool: .openWebUI)
    }

    @Test("sync inserts one read, pid-less row per chat")
    func syncInserts() throws {
        let db = try SeshctlDatabase.temporary()
        let now = Date(timeIntervalSince1970: 10_000)
        let changes = try db.syncOpenWebUIChats([chat("a", updated: 9_990), chat("b", updated: 1_000)], now: now)
        #expect(changes == 2)
        let byChat = Dictionary(uniqueKeysWithValues: try rows(db).map { ($0.conversationId!, $0) })
        let a = try #require(byChat["a"])
        #expect(a.tool == .openWebUI)
        #expect(a.pid == nil)
        #expect(a.status == .idle)
        #expect(a.lastAsk == "q")
        #expect(a.lastReply == "r")
        #expect(a.directory == "Open WebUI")
        #expect(a.hostAppBundleId == OpenWebUI.bundleId)
        #expect(a.hostAppName == "Open WebUI")
        #expect(a.updatedAt == Date(timeIntervalSince1970: 9_990))
        #expect(a.lastReadAt == a.updatedAt)
        #expect(byChat["b"]?.status == .completed)
    }

    @Test("sync writes nothing when nothing changed, and the reaper ignores the rows")
    func syncIsIdempotent() throws {
        let db = try SeshctlDatabase.temporary()
        let now = Date(timeIntervalSince1970: 10_000)
        try db.syncOpenWebUIChats([chat("a", updated: 9_990)], now: now)
        #expect(try db.syncOpenWebUIChats([chat("a", updated: 9_990)], now: now) == 0)
        #expect(try db.reapStaleSessions(isProcessAlive: { _ in false }) == 0)
        #expect(try rows(db).first?.status == .idle)
    }

    @Test("sync updates in place: new reply is unread, status follows the clock")
    func syncUpdates() throws {
        let db = try SeshctlDatabase.temporary()
        try db.syncOpenWebUIChats([chat("a", updated: 9_000)], now: Date(timeIntervalSince1970: 9_000))
        let id = try #require(try rows(db).first?.id)

        try db.syncOpenWebUIChats([chat("a", updated: 9_500, reply: "streaming", generating: true)],
                                  now: Date(timeIntervalSince1970: 9_501))
        var row = try #require(try rows(db).first)
        #expect(row.id == id)
        #expect(row.status == .working)
        #expect(row.lastReply == "streaming")

        try db.syncOpenWebUIChats([chat("a", updated: 9_600, reply: "done")], now: Date(timeIntervalSince1970: 9_601))
        row = try #require(try rows(db).first)
        #expect(row.status == .idle)
        #expect(row.updatedAt > row.lastReadAt!)

        // An hour later, unchanged chat → completed.
        try db.syncOpenWebUIChats([chat("a", updated: 9_600, reply: "done")], now: Date(timeIntervalSince1970: 9_600 + 3_700))
        row = try #require(try rows(db).first)
        #expect(row.status == .completed)
        #expect(try rows(db).count == 1)
    }

    @Test("sync honours Open WebUI's last_read_at, but never moves it back")
    func syncLastRead() throws {
        let db = try SeshctlDatabase.temporary()
        let now = Date(timeIntervalSince1970: 10_000)
        try db.syncOpenWebUIChats([chat("a", updated: 9_000)], now: now)
        try db.syncOpenWebUIChats([chat("a", updated: 9_500)], now: now)
        #expect(try rows(db).first?.lastReadAt == Date(timeIntervalSince1970: 9_000))
        try db.syncOpenWebUIChats([chat("a", updated: 9_500, lastRead: 9_600)], now: now)
        #expect(try rows(db).first?.lastReadAt == Date(timeIntervalSince1970: 9_600))
        try db.syncOpenWebUIChats([chat("a", updated: 9_500, lastRead: 9_100)], now: now)
        #expect(try rows(db).first?.lastReadAt == Date(timeIntervalSince1970: 9_600))
    }

    @Test("a row ended with x stays ended until the chat has new activity")
    func syncRespectsUserEnd() throws {
        // `endSession` stamps the row with the real clock, so the chat's
        // times have to be real too.
        let db = try SeshctlDatabase.temporary()
        let start = Date().timeIntervalSince1970
        try db.syncOpenWebUIChats([chat("a", updated: start - 10)], now: Date(timeIntervalSince1970: start))
        let row = try #require(try rows(db).first)
        try db.endSession(id: row.id, status: .stale)

        try db.syncOpenWebUIChats([chat("a", updated: start - 10)], now: Date(timeIntervalSince1970: start + 2))
        #expect(try rows(db).first?.status == .stale)

        let later = Date().timeIntervalSince1970 + 60
        try db.syncOpenWebUIChats([chat("a", updated: later)], now: Date(timeIntervalSince1970: later + 1))
        let revived = try #require(try rows(db).first)
        #expect(revived.status == .idle)
    }

    @Test("sync deletes rows for chats that are gone, and duplicate rows; leaves other tools alone")
    func syncDeletes() throws {
        let db = try SeshctlDatabase.temporary()
        let now = Date(timeIntervalSince1970: 10_000)
        try db.syncOpenWebUIChats([chat("a", updated: 9_990), chat("b", updated: 9_980)], now: now)
        // A stray second row for "a" (e.g. from an older build).
        try db.startSession(conversationId: "a", tool: .openWebUI, directory: "Open WebUI")
        let claude = try db.startSession(tool: .claude, directory: "/tmp", pid: 4242)

        try db.syncOpenWebUIChats([chat("a", updated: 9_990)], now: now)
        let remaining = try rows(db)
        #expect(remaining.map(\.conversationId) == ["a"])
        #expect(try db.getSession(id: claude.id) != nil)
    }

    @Test("sync de-duplicates repeated chat ids")
    func syncRepeatedIds() throws {
        let db = try SeshctlDatabase.temporary()
        try db.syncOpenWebUIChats([chat("a", updated: 9_990), chat("a", updated: 9_000)], now: Date(timeIntervalSince1970: 10_000))
        #expect(try rows(db).count == 1)
        #expect(try rows(db).first?.updatedAt == Date(timeIntervalSince1970: 9_990))
    }
}
