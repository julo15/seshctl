import Foundation
import GRDB
import SeshctlCore

/// Indexes Open WebUI chats from the desktop app's database
/// (`~/Library/Application Support/open-webui/data/webui.db`) for History.
///
/// Open WebUI keeps one row per message in `chat_message`, updated in place
/// while a reply streams. The adapter indexes user messages and finished
/// (`done`) assistant messages, so a half-streamed reply is never stored, and
/// reports each chat's title (skipping the "New Chat" placeholder).
///
/// The cursor holds the newest `updated_at` seen for messages and for chats.
/// Reads use `>=`, not `>`: a row written later in the same second as the
/// cursor would otherwise be skipped for good. Re-reading that second is
/// harmless, because the store dedupes on `(text_hash, agent, session_id)`.
/// An edited message is stored again under its new text; the old text stays
/// searchable, as it does for every adapter.
public struct OpenWebUIAdapter: Adapter {
    public let name = SessionTool.openWebUI.rawValue

    public struct OpenWebUICursor: Codable, Equatable, Sendable {
        public var messageUpdatedAt: Int64
        public var chatUpdatedAt: Int64
        public init(messageUpdatedAt: Int64 = 0, chatUpdatedAt: Int64 = 0) {
            self.messageUpdatedAt = messageUpdatedAt
            self.chatUpdatedAt = chatUpdatedAt
        }
    }

    private let databaseURL: URL

    public init(databaseURL: URL? = nil) {
        self.databaseURL = databaseURL
            ?? OpenWebUI.databaseURL(appSupportRoot: OpenWebUI.defaultAppSupportRoot)
    }

    public func load(cursor: Data?) async throws -> (entries: [HistoryEntry], newCursor: Data) {
        let result = try await loadWithTitles(cursor: cursor)
        return (result.entries, result.newCursor)
    }

    public func loadWithTitles(cursor: Data?) async throws -> AdapterLoad {
        var current = Self.decodeCursor(cursor)
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return AdapterLoad(entries: [], newCursor: Self.encodeCursor(current))
        }
        do {
            let (entries, titles, next) = try readSync(cursor: current)
            current = next
            return AdapterLoad(entries: entries, titles: titles, newCursor: Self.encodeCursor(current))
        } catch {
            // Schema we don't understand, or the database is mid-migration.
            // Keep the cursor so the next pass retries.
            AdapterHelpers.warn("warning: failed to read \(databaseURL.path): \(error)")
            return AdapterLoad(entries: [], newCursor: Self.encodeCursor(current))
        }
    }

    /// Synchronous on purpose: inside an `async` function GRDB would pick
    /// its async `read`, which hops threads for a sub-millisecond query.
    private func readSync(cursor: OpenWebUICursor) throws -> ([HistoryEntry], [IndexedTitle], OpenWebUICursor) {
        let queue = try OpenWebUI.openReadOnly(databaseURL: databaseURL)
        return try queue.read { db in try read(db, cursor: cursor) }
    }

    private func read(_ db: Database, cursor: OpenWebUICursor) throws -> ([HistoryEntry], [IndexedTitle], OpenWebUICursor) {
        var next = cursor
        var entries: [HistoryEntry] = []
        let messages = try Row.fetchAll(db, sql: """
            SELECT m.chat_id, m.role, m.content, m.created_at, m.updated_at,
                   CASE WHEN json_valid(c.chat) THEN json_extract(c.chat, '$.working_directory') END AS working_directory
            FROM chat_message m
            JOIN chat c ON c.id = m.chat_id
            WHERE m.updated_at >= ?
              AND (m.role = 'user' OR (m.role = 'assistant' AND m.done = 1))
            ORDER BY m.updated_at
            """, arguments: [cursor.messageUpdatedAt])
        for row in messages {
            let updated: Int64 = row["updated_at"] ?? 0
            next.messageUpdatedAt = max(next.messageUpdatedAt, updated)
            guard let chatId: String = row["chat_id"], OpenWebUI.isValidChatId(chatId),
                  let role: String = row["role"],
                  let text = OpenWebUI.messageText(fromContent: row["content"]) else { continue }
            let created: Int64 = row["created_at"] ?? updated
            let directory: String? = row["working_directory"]
            entries.append(HistoryEntry(
                agent: name,
                role: role,
                sessionID: chatId,
                project: (directory?.isEmpty == false ? directory : nil) ?? OpenWebUI.appName,
                timestamp: OpenWebUI.date(fromEpoch: created).timeIntervalSince1970,
                text: text,
                textHash: HistoryEntry.textHash(for: text)
            ))
        }

        var titles: [IndexedTitle] = []
        let chats = try Row.fetchAll(db, sql: """
            SELECT id, title, updated_at FROM chat WHERE updated_at >= ? ORDER BY updated_at
            """, arguments: [cursor.chatUpdatedAt])
        for row in chats {
            let updated: Int64 = row["updated_at"] ?? 0
            next.chatUpdatedAt = max(next.chatUpdatedAt, updated)
            guard let chatId: String = row["id"], OpenWebUI.isValidChatId(chatId),
                  let title = OpenWebUIChat(
                      id: chatId, title: row["title"], createdAt: Date(), updatedAt: Date()
                  ).displayTitle else { continue }
            titles.append(IndexedTitle(agent: name, sessionID: chatId, aiTitle: title, customTitle: nil))
        }
        return (entries, titles, next)
    }

    static func decodeCursor(_ data: Data?) -> OpenWebUICursor {
        guard let data, !data.isEmpty,
              let decoded = try? JSONDecoder().decode(OpenWebUICursor.self, from: data) else {
            return OpenWebUICursor()
        }
        return decoded
    }

    static func encodeCursor(_ cursor: OpenWebUICursor) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(cursor)) ?? Data()
    }
}
