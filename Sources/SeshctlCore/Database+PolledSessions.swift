import Foundation
import GRDB

extension SeshctlDatabase {
    /// Row previews keep the first 500 characters, like the hook-fed rows.
    private static func clipPreview(_ text: String) -> String { String(text.prefix(500)) }

    /// Mirror a polled tool's sessions into `sessions`, one row per session.
    ///
    /// Polled tools (Open WebUI, OpenCode) have no hooks, so this is how
    /// their sessions become panel rows. Each one owns exactly one row,
    /// matched on `conversation_id` (the tool's session id) and `tool`,
    /// whatever the row's status, and updated in place, never ended and
    /// re-inserted. `pid` stays nil, so the stale reaper leaves the rows
    /// alone; status comes from `PolledSession.sessionStatus(now:)`. Only
    /// rows of `tool` are read or written.
    ///
    /// - A row the user ended (`x` sets `stale`; `canceled` too) stays ended
    ///   until the session has activity newer than the row.
    /// - `last_read_at` only moves forward. A new row starts read, and the
    ///   tool's own read time counts, so a chat read in Open WebUI isn't
    ///   unread here.
    /// - Rows whose session is no longer in `polled` (deleted, archived, or
    ///   out of the reader's window) are deleted. History search still finds
    ///   them.
    ///
    /// Writes only rows that changed, so calling it on every refresh is cheap.
    /// Returns the number of rows inserted, updated or deleted.
    @discardableResult
    public func syncPolledSessions(
        _ polled: [PolledSession], tool: SessionTool,
        hostAppBundleId: String, hostAppName: String, now: Date = Date()
    ) throws -> Int {
        try dbPool.write { db in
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
            for chat in polled where seen.insert(chat.id).inserted {
                let status = chat.sessionStatus(now: now)
                if let current = byChatId[chat.id] {
                    var session = current
                    let userEnded = current.status == .stale || current.status == .canceled
                    if !(userEnded && chat.updatedAt <= current.updatedAt) {
                        session.status = status
                        session.updatedAt = chat.updatedAt
                    }
                    session.directory = chat.directory
                    session.lastAsk = chat.lastAsk.map(Self.clipPreview)
                    session.lastReply = chat.lastReply.map(Self.clipPreview)
                    session.startedAt = chat.createdAt
                    // Only a lookup that found a repo replaces the stored
                    // one: a deleted folder or a failed `git` run keeps the
                    // row's color and repo group.
                    if let repo = chat.gitRepoName {
                        session.gitRepoName = repo
                        session.gitBranch = chat.gitBranch
                    }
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
                        directory: chat.directory,
                        launchDirectory: nil,
                        hostWorkspaceFolder: nil,
                        lastAsk: chat.lastAsk.map(Self.clipPreview),
                        lastReply: chat.lastReply.map(Self.clipPreview),
                        status: status,
                        pid: nil,
                        hostAppBundleId: hostAppBundleId,
                        hostAppName: hostAppName,
                        windowId: nil,
                        transcriptPath: nil,
                        gitRepoName: chat.gitRepoName,
                        gitBranch: chat.gitBranch,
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

    /// `syncPolledSessions` for Open WebUI's chats.
    @discardableResult
    public func syncOpenWebUIChats(_ chats: [OpenWebUIChat], now: Date = Date()) throws -> Int {
        try syncPolledSessions(
            chats.map(\.polledSession), tool: .openWebUI,
            hostAppBundleId: OpenWebUI.bundleId, hostAppName: OpenWebUI.appName, now: now)
    }
}
