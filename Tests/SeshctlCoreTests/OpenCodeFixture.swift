import Foundation
import GRDB
import SeshctlCore

// The same file sits in SeshctlCoreTests, SeshctlRecallTests/Adapters and
// SeshctlUITests: SwiftPM test targets can't share sources. Keep them in step.
/// Builds an OpenCode data folder with an `opencode.db` holding the three
/// tables seshctl reads. The DDL is OpenCode 2.4.4's
/// (`packages/core/src/database/schema.gen.ts`), minus foreign keys to tables
/// that aren't created here.
struct OpenCodeFixture {
    let root: URL
    var databaseURL: URL { OpenCode.databaseURL(dataRoot: root) }

    /// One row of `session_message`, with its `session_part` rows.
    struct Message {
        var type: String
        /// `data` JSON. Built from `text` / `completed` when nil.
        var data: [String: Any]? = nil
        var text: String? = nil
        /// Assistant only: sets `$.time.completed`.
        var completed: Bool = true
        var parts: [Part] = []
        var time: Int64
        var updated: Int64? = nil
        /// `time_updated` of the parts, when it differs from the message's:
        /// OpenCode rewrites a streaming part without touching its message.
        var partsUpdated: Int64? = nil

        static func user(_ text: String, at time: Int64) -> Message {
            Message(type: "user", text: text, time: time)
        }

        static func assistant(_ parts: [Part], at time: Int64, completed: Bool = true) -> Message {
            Message(type: "assistant", completed: completed, parts: parts, time: time)
        }
    }

    struct Part {
        var type: String
        var data: [String: Any]
        static func text(_ text: String) -> Part { Part(type: "text", data: ["text": text]) }
        static func reasoning(_ text: String) -> Part { Part(type: "reasoning", data: ["text": text]) }
        static func tool(_ name: String) -> Part {
            Part(type: "tool", data: ["id": "call_1", "name": name, "state": ["status": "completed"]])
        }
    }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: databaseURL.path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: """
                CREATE TABLE `session_v2` (
                  `id` text PRIMARY KEY, `project_id` text NOT NULL, `workspace_id` text, `parent_id` text,
                  `fork_session_id` text, `fork_boundary` text, `slug` text NOT NULL, `directory` text NOT NULL,
                  `path` text, `title` text, `version` text NOT NULL, `share_url` text,
                  `summary_additions` integer, `summary_deletions` integer, `summary_files` integer,
                  `summary_diffs` text, `metadata` text, `cost` real DEFAULT 0 NOT NULL,
                  `tokens_input` integer DEFAULT 0 NOT NULL, `tokens_output` integer DEFAULT 0 NOT NULL,
                  `tokens_reasoning` integer DEFAULT 0 NOT NULL, `tokens_cache_read` integer DEFAULT 0 NOT NULL,
                  `tokens_cache_write` integer DEFAULT 0 NOT NULL, `revert` text, `permission` text, `agent` text,
                  `model` text, `time_created` integer NOT NULL, `time_updated` integer NOT NULL,
                  `time_busy` integer, `time_idle` integer, `time_viewed` integer, `idle_outcome` text,
                  `time_compacting` integer, `time_archived` integer, `time_suspended` integer,
                  `resume_attempts` integer DEFAULT 0 NOT NULL
                );
                CREATE TABLE `session_message` (
                  `id` text PRIMARY KEY, `session_id` text NOT NULL, `type` text NOT NULL, `seq` integer NOT NULL,
                  `time_created` integer NOT NULL, `time_updated` integer NOT NULL, `data` text NOT NULL,
                  CONSTRAINT `fk_session_message_session_id_session_v2_id_fk` FOREIGN KEY (`session_id`) REFERENCES `session_v2`(`id`) ON DELETE CASCADE
                );
                CREATE TABLE `session_part` (
                  `message_id` text NOT NULL, `session_id` text NOT NULL, `ordinal` integer NOT NULL,
                  `type` text NOT NULL, `call_id` text, `time_created` integer NOT NULL,
                  `time_updated` integer NOT NULL, `data` text NOT NULL,
                  CONSTRAINT `session_part_pk` PRIMARY KEY(`message_id`, `ordinal`),
                  CONSTRAINT `fk_session_part_message_id_session_message_id_fk` FOREIGN KEY (`message_id`) REFERENCES `session_message`(`id`) ON DELETE CASCADE,
                  CONSTRAINT `fk_session_part_session_id_session_v2_id_fk` FOREIGN KEY (`session_id`) REFERENCES `session_v2`(`id`) ON DELETE CASCADE
                );
                CREATE UNIQUE INDEX `session_message_session_seq_idx` ON `session_message` (`session_id`,`seq`);
                CREATE INDEX `session_message_session_type_seq_idx` ON `session_message` (`session_id`,`type`,`seq`);
                CREATE INDEX `session_part_session_message_idx` ON `session_part` (`session_id`,`message_id`,`ordinal`);
                CREATE INDEX `session_v2_parent_idx` ON `session_v2` (`parent_id`);
                """)
        }
    }

    private static func json(_ object: [String: Any]) throws -> String {
        String(data: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)!
    }

    /// Times are epoch milliseconds, as OpenCode writes them. `created`
    /// defaults to `updated`: a session with no messages was last touched
    /// when it was made.
    func addSession(
        id: String, parent: String? = nil, directory: String = "/repo", title: String? = "Session",
        model: String? = #"{"id":"gpt-oss:20b","providerID":"ollama"}"#,
        created: Int64? = nil, updated: Int64, busy: Int64? = nil, idle: Int64? = nil,
        archived: Int64? = nil, messages: [Message] = []
    ) throws {
        try DatabaseQueue(path: databaseURL.path).write { db in
            try db.execute(sql: """
                INSERT INTO session_v2 (id, project_id, parent_id, slug, directory, title, version, model,
                    time_created, time_updated, time_busy, time_idle, time_archived)
                VALUES (?, 'prj', ?, 'slug', ?, ?, '2.4.4', ?, ?, ?, ?, ?, ?)
                """, arguments: [id, parent, directory, title, model, created ?? updated, updated, busy, idle, archived])
            for (index, message) in messages.enumerated() {
                try Self.insert(message, seq: index, sessionId: id, db: db)
            }
        }
    }

    /// Append a message after the session's existing ones.
    func addMessage(_ message: Message, sessionId: String) throws {
        try DatabaseQueue(path: databaseURL.path).write { db in
            let seq = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(seq), -1) + 1 FROM session_message WHERE session_id = ?",
                                       arguments: [sessionId]) ?? 0
            try Self.insert(message, seq: seq, sessionId: sessionId, db: db)
        }
    }

    private static func insert(_ message: Message, seq: Int, sessionId: String, db: Database) throws {
        var data = message.data ?? [:]
        if message.data == nil {
            if let text = message.text { data["text"] = text }
            if message.type == "assistant" {
                data["time"] = message.completed ? ["created": message.time, "completed": message.time] : ["created": message.time]
            }
        }
        let messageId = "msg_\(sessionId)_\(seq)"
        try db.execute(sql: """
            INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, arguments: [messageId, sessionId, message.type, seq, message.time, message.updated ?? message.time, try json(data)])
        for (ordinal, part) in message.parts.enumerated() {
            try db.execute(sql: """
                INSERT INTO session_part (message_id, session_id, ordinal, type, time_created, time_updated, data)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [messageId, sessionId, ordinal, part.type, message.time,
                                 message.partsUpdated ?? message.updated ?? message.time, try json(part.data)])
        }
    }

    /// Finish the session's newest assistant message, as OpenCode does when
    /// a turn ends: mark it complete and record the session going idle.
    func finishReply(sessionId: String, at time: Int64) throws {
        try DatabaseQueue(path: databaseURL.path).write { db in
            try db.execute(sql: """
                UPDATE session_message SET time_updated = ?, data = json_set(data, '$.time.completed', ?)
                WHERE id = (SELECT id FROM session_message WHERE session_id = ? AND type = 'assistant' ORDER BY seq DESC LIMIT 1)
                """, arguments: [time, time, sessionId])
            try db.execute(sql: "UPDATE session_v2 SET time_idle = ?, time_updated = ? WHERE id = ?",
                           arguments: [time, time, sessionId])
        }
    }

    /// A session-row write only: the reader doesn't count it as activity,
    /// so don't use it to make a session look used.
    func rename(sessionId: String, title: String, at time: Int64) throws {
        try DatabaseQueue(path: databaseURL.path).write { db in
            try db.execute(sql: "UPDATE session_v2 SET title = ?, time_updated = ? WHERE id = ?",
                           arguments: [title, time, sessionId])
        }
    }

    /// One finished exchange: a user ask and an assistant reply.
    static func exchange(ask: String, reply: String, at time: Int64, completed: Bool = true) -> [Message] {
        [.user(ask, at: time), .assistant([.text(reply)], at: time, completed: completed)]
    }
}
