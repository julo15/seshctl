import Foundation
import GRDB
import SeshctlCore

// Copy of `Tests/SeshctlCoreTests/OpenWebUITests.swift`'s fixture: SwiftPM
// test targets can't share sources. Keep the two in step.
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
