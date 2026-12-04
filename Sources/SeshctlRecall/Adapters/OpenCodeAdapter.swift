import Foundation
import GRDB
import SeshctlCore

/// Indexes OpenCode sessions from its database
/// (`~/.local/share/opencode/opencode.db`) for History.
///
/// It indexes `user` messages and finished assistant messages (those with
/// `$.time.completed`), one entry per message with its `text` parts joined,
/// so a half-streamed reply is never stored and reasoning and tool output
/// stay out. Subagent sessions (`parent_id` set) are skipped: their "user"
/// message is the prompt the parent agent wrote, not something the user
/// typed. Titles come from `session_v2.title`.
///
/// The cursor holds the newest `time_updated` (ms) seen for messages and for
/// sessions. Reads use `>=`, not `>`: a row written later in the same
/// millisecond as the cursor would otherwise be skipped for good. Re-reading
/// it is harmless, because the store dedupes on
/// `(text_hash, agent, session_id)`.
public struct OpenCodeAdapter: Adapter {
    public let name = SessionTool.openCode.rawValue

    public struct OpenCodeCursor: Codable, Equatable, Sendable {
        public var messageUpdatedAt: Int64
        public var sessionUpdatedAt: Int64
        public init(messageUpdatedAt: Int64 = 0, sessionUpdatedAt: Int64 = 0) {
            self.messageUpdatedAt = messageUpdatedAt
            self.sessionUpdatedAt = sessionUpdatedAt
        }
    }

    private let databaseURL: URL

    public init(databaseURL: URL? = nil) {
        self.databaseURL = databaseURL ?? OpenCode.databaseURL(dataRoot: OpenCode.dataRoot())
    }

    public func load(cursor: Data?) async throws -> (entries: [HistoryEntry], newCursor: Data) {
        let result = try await loadWithTitles(cursor: cursor)
        return (result.entries, result.newCursor)
    }

    public func loadWithTitles(cursor: Data?) async throws -> AdapterLoad {
        let current = Self.decodeCursor(cursor)
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return AdapterLoad(entries: [], newCursor: Self.encodeCursor(current))
        }
        do {
            let (entries, titles, next) = try readSync(cursor: current)
            return AdapterLoad(entries: entries, titles: titles, newCursor: Self.encodeCursor(next))
        } catch {
            // Schema we don't understand, or the database is mid-migration.
            // Keep the cursor so the next pass retries.
            AdapterHelpers.warn("warning: failed to read \(databaseURL.path): \(error)")
            return AdapterLoad(entries: [], newCursor: Self.encodeCursor(current))
        }
    }

    /// Synchronous on purpose: inside an `async` function GRDB would pick
    /// its async `read`, which hops threads for a short query.
    private func readSync(cursor: OpenCodeCursor) throws -> ([HistoryEntry], [IndexedTitle], OpenCodeCursor) {
        let queue = try OpenCode.openReadOnly(databaseURL: databaseURL)
        return try queue.read { db in try read(db, cursor: cursor) }
    }

    private func read(_ db: Database, cursor: OpenCodeCursor) throws -> ([HistoryEntry], [IndexedTitle], OpenCodeCursor) {
        var next = cursor
        var entries: [HistoryEntry] = []
        let messages = try Row.fetchAll(db, sql: """
            SELECT m.session_id, m.type, m.data, m.time_created, m.time_updated, s.directory,
                   CASE WHEN m.type = 'assistant'
                        THEN \(OpenCode.textPartsSQL(sessionId: "m.session_id", messageId: "m.id")) END AS part_text
            FROM session_message m
            JOIN session_v2 s ON s.id = m.session_id
            WHERE m.time_updated >= ? AND m.type IN ('user', 'assistant') AND s.parent_id IS NULL
            ORDER BY m.time_updated
            """, arguments: [cursor.messageUpdatedAt])
        for row in messages {
            let updated: Int64 = row["time_updated"] ?? 0
            next.messageUpdatedAt = max(next.messageUpdatedAt, updated)
            guard let sessionId: String = row["session_id"], OpenCode.isValidSessionId(sessionId),
                  let type: String = row["type"] else { continue }
            let data: String? = row["data"]
            let text: String?
            if type == "user" {
                text = OpenCode.userText(fromData: data)
            } else {
                // An unfinished reply is skipped. Marking it complete updates
                // the message, which brings it back past the cursor.
                guard OpenCode.assistantIsCompleted(messageData: data) else { continue }
                text = OpenCode.assistantText(partText: row["part_text"], messageData: data)
            }
            guard let text else { continue }
            let created: Int64 = row["time_created"] ?? updated
            let directory: String? = row["directory"]
            entries.append(HistoryEntry(
                agent: name,
                role: type,
                sessionID: sessionId,
                project: (directory?.isEmpty == false ? directory : nil) ?? OpenCode.appName,
                timestamp: OpenCode.date(fromMillis: created).timeIntervalSince1970,
                text: text,
                textHash: HistoryEntry.textHash(for: text)
            ))
        }

        var titles: [IndexedTitle] = []
        let sessions = try Row.fetchAll(db, sql: """
            SELECT id, title, time_updated FROM session_v2
            WHERE time_updated >= ? AND parent_id IS NULL ORDER BY time_updated
            """, arguments: [cursor.sessionUpdatedAt])
        for row in sessions {
            let updated: Int64 = row["time_updated"] ?? 0
            next.sessionUpdatedAt = max(next.sessionUpdatedAt, updated)
            guard let sessionId: String = row["id"], OpenCode.isValidSessionId(sessionId),
                  let title = OpenCode.displayTitle(row["title"]) else { continue }
            titles.append(IndexedTitle(agent: name, sessionID: sessionId, aiTitle: title, customTitle: nil))
        }
        return (entries, titles, next)
    }

    static func decodeCursor(_ data: Data?) -> OpenCodeCursor {
        guard let data, !data.isEmpty,
              let decoded = try? JSONDecoder().decode(OpenCodeCursor.self, from: data) else {
            return OpenCodeCursor()
        }
        return decoded
    }

    static func encodeCursor(_ cursor: OpenCodeCursor) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(cursor)) ?? Data()
    }
}
