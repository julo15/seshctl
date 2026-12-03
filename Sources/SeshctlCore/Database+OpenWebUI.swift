import Foundation
import GRDB

extension SeshctlDatabase {
    /// Row previews keep the first 500 characters, like the hook-fed rows.
    private static func clipPreview(_ text: String) -> String { String(text.prefix(500)) }

    /// Mirror Open WebUI chats into `sessions`, one row per chat.
    ///
    /// Open WebUI has no hooks, so this is how its chats become panel rows.
    /// Each chat owns exactly one row, matched on `conversation_id` (the chat
    /// id) and `tool`, whatever the row's status, and updated in place, never
    /// ended and re-inserted. `pid` stays nil, so the stale reaper leaves the
    /// rows alone; status comes from `OpenWebUIChat.sessionStatus(now:)`.
    ///
    /// - A row the user ended (`x` sets `stale`; `canceled` too) stays ended
    ///   until the chat has activity newer than the row.
    /// - `last_read_at` only moves forward. A new row starts read, and Open
    ///   WebUI's own `last_read_at` counts, so a chat read in Open WebUI isn't
    ///   unread here.
    /// - Rows whose chat is no longer in `chats` (deleted, archived, or out
    ///   of the reader's window) are deleted. History search still finds them.
    ///
    /// Writes only rows that changed, so calling it on every refresh is cheap.
    /// Returns the number of rows inserted, updated or deleted.
    @discardableResult
    public func syncOpenWebUIChats(_ chats: [OpenWebUIChat], now: Date = Date()) throws -> Int {
        try dbPool.write { db in
            let tool = SessionTool.openWebUI
            let existing = try Session
                .filter(Column("tool") == tool.rawValue)
                .fetchAll(db)
            var byChatId: [String: Session] = [:]
            var duplicates: [Session] = []
            for session in existing.sorted(by: { $0.updatedAt > $1.updatedAt }) {
                guard let chatId = session.conversationId, byChatId[chatId] == nil else {
                    duplicates.append(session)
                    continue
                }
                byChatId[chatId] = session
            }

            var changes = 0
            var seen = Set<String>()
            for chat in chats where seen.insert(chat.id).inserted {
                let status = chat.sessionStatus(now: now)
                if let current = byChatId[chat.id] {
                    var session = current
                    let userEnded = current.status == .stale || current.status == .canceled
                    if !(userEnded && chat.updatedAt <= current.updatedAt) {
                        session.status = status
                        session.updatedAt = chat.updatedAt
                    }
                    session.directory = chat.sessionDirectory
                    session.lastAsk = chat.lastAsk.map(Self.clipPreview)
                    session.lastReply = chat.lastReply.map(Self.clipPreview)
                    session.startedAt = chat.createdAt
                    if let read = chat.lastReadAt, read > (session.lastReadAt ?? .distantPast) {
                        session.lastReadAt = read
                    }
                    if session != current {
                        try session.update(db)
                        changes += 1
                    }
                } else {
                    let session = Session(
                        id: UUID().uuidString,
                        conversationId: chat.id,
                        tool: tool,
                        directory: chat.sessionDirectory,
                        launchDirectory: nil,
                        hostWorkspaceFolder: nil,
                        lastAsk: chat.lastAsk.map(Self.clipPreview),
                        lastReply: chat.lastReply.map(Self.clipPreview),
                        status: status,
                        pid: nil,
                        hostAppBundleId: OpenWebUI.bundleId,
                        hostAppName: OpenWebUI.appName,
                        windowId: nil,
                        transcriptPath: nil,
                        gitRepoName: nil,
                        gitBranch: nil,
                        launchArgs: nil,
                        startedAt: chat.createdAt,
                        updatedAt: chat.updatedAt,
                        lastReadAt: max(chat.updatedAt, chat.lastReadAt ?? .distantPast)
                    )
                    try session.insert(db)
                    changes += 1
                }
            }

            let gone = existing.filter { session in
                guard let chatId = session.conversationId else { return true }
                return !seen.contains(chatId)
            } + duplicates.filter { session in
                session.conversationId.map(seen.contains) ?? false
            }
            for session in gone {
                if try session.delete(db) { changes += 1 }
            }
            return changes
        }
    }
}
