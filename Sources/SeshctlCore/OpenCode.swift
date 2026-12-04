import Foundation
import GRDB
import os

/// Registry for OpenCode (the desktop app, bundle `ai.opencode.desktop`, and
/// the `opencode` TUI).
///
/// OpenCode has no hooks seshctl can use cheaply, but both front ends write
/// every session to one SQLite database, so seshctl polls it:
/// `OpenCodeSessionReader` for panel rows, `OpenCodeAdapter` for History
/// search. It isn't a `TerminalApp`: polled rows have no PID, so a running
/// TUI tab can't be focused, only reopened. A session opens in the desktop
/// app through `opencode://session/<id>`, or in a terminal with
/// `opencode -s <id>`. Foundation + GRDB only.
///
/// Schema read here (OpenCode 2.4.x): `session_v2`, `session_message`
/// (`type`, `seq`, `data` JSON) and `session_part` (`message_id`, `ordinal`,
/// `type`, `data` JSON). All times are epoch milliseconds.
public enum OpenCode {
    public static let bundleId = "ai.opencode.desktop"
    public static let appName = "OpenCode"
    public static let urlScheme = "opencode"
    /// The CLI's name on PATH.
    public static let cliName = "opencode"

    /// OpenCode's data folder: `$XDG_DATA_HOME/opencode` when that's set to
    /// an absolute path, else `~/.local/share/opencode`. A GUI app rarely has
    /// `XDG_DATA_HOME`, so a user who relocated it in their shell profile
    /// only is read from the default.
    public static func dataRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let xdg = environment["XDG_DATA_HOME"], xdg.hasPrefix("/") {
            return URL(fileURLWithPath: xdg, isDirectory: true)
                .appendingPathComponent("opencode", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode", isDirectory: true)
    }

    /// `<root>/opencode.db`.
    public static func databaseURL(dataRoot: URL) -> URL {
        dataRoot.appendingPathComponent("opencode.db")
    }

    /// True for ids the desktop app's own deep-link parser accepts: `ses`
    /// followed by ASCII letters, digits, `.`, `_` or `-`, at most 256
    /// characters, with no `..`. Ids come from another app's database, so
    /// this gate runs before one is put into a URL or a shell command. None
    /// of the allowed characters is special to a shell, and the `ses` prefix
    /// keeps an id from being read as a flag.
    public static func isValidSessionId(_ id: String) -> Bool {
        let scalars = id.unicodeScalars
        guard id.hasPrefix("ses"), (4...256).contains(scalars.count), !id.contains("..") else { return false }
        return scalars.allSatisfy { scalar in
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9", ".", "_", "-": return true
            default: return false
            }
        }
    }

    /// Deep link that switches the desktop app to a session, or nil if the
    /// id fails `isValidSessionId`.
    public static func sessionDeepLink(sessionId: String) -> URL? {
        guard isValidSessionId(sessionId) else { return nil }
        return URL(string: "\(urlScheme)://session/\(sessionId)")
    }

    /// `opencode -s <id>`, which continues a session in the TUI, or nil if
    /// the id fails `isValidSessionId`.
    public static func resumeCommand(sessionId: String) -> String? {
        guard isValidSessionId(sessionId) else { return nil }
        return "\(cliName) -s \(sessionId)"
    }

    /// Open the database read-only. OpenCode runs it in WAL mode and keeps
    /// writing while we read; a read-only connection never takes a write lock
    /// and never checkpoints OpenCode's WAL.
    public static func openReadOnly(databaseURL: URL) throws -> DatabaseQueue {
        var config = Configuration()
        config.readonly = true
        config.label = "opencode"
        return try DatabaseQueue(path: databaseURL.path, configuration: config)
    }

    public static func date(fromMillis value: Int64) -> Date {
        Date(timeIntervalSince1970: Double(value) / 1000)
    }

    /// SQL expression for the text of one assistant message's `text` parts,
    /// joined in order, given SQL expressions for its session and message
    /// ids. Reasoning and tool parts are left out. NULL when it has none.
    public static func textPartsSQL(sessionId: String, messageId: String) -> String {
        """
        (SELECT group_concat(part_text, char(10)) FROM (
            SELECT CASE WHEN json_valid(p.data) THEN json_extract(p.data, '$.text') END AS part_text
            FROM session_part p
            WHERE p.session_id = \(sessionId) AND p.message_id = \(messageId) AND p.type = 'text'
            ORDER BY p.ordinal))
        """
    }

    private static func object(_ raw: String?) -> [String: Any]? {
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func nonBlank(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// The text of a `user` message: `$.text` of its `data`.
    public static func userText(fromData raw: String?) -> String? {
        nonBlank(object(raw)?["text"] as? String)
    }

    /// An assistant message's text. Normally that's its `text` rows in
    /// `session_part` (`partText`, from `textPartsSQL`). With OpenCode's
    /// `experimental.part_rows` off, and on messages written before part rows
    /// existed, the parts sit inline in the message's `data` at `$.content[]`
    /// instead, so that's read when there are no rows.
    public static func assistantText(partText: String?, messageData raw: String?) -> String? {
        if let text = nonBlank(partText) { return text }
        guard let content = object(raw)?["content"] as? [Any] else { return nil }
        let texts = content.compactMap { item -> String? in
            guard let part = item as? [String: Any], part["type"] as? String == "text" else { return nil }
            return part["text"] as? String
        }
        return nonBlank(texts.joined(separator: "\n"))
    }

    /// True once an assistant message has finished (`$.time.completed` is set).
    public static func assistantIsCompleted(messageData raw: String?) -> Bool {
        guard let time = object(raw)?["time"] as? [String: Any], let completed = time["completed"] else { return false }
        return !(completed is NSNull)
    }

    /// The model id out of `session_v2.model` (`{"id": …, "providerID": …}`).
    public static func modelId(fromJSON raw: String?) -> String? {
        nonBlank(object(raw)?["id"] as? String)
    }

    /// A session title fit for a headline: trimmed, and nil when it's blank
    /// or still the placeholder OpenCode stores until it generates one
    /// (`New session - 2026-12-03T21:44:00.000Z`, or `Child session - …`).
    /// A nil title lets the row fall back to the branch or folder, and
    /// History to the session's first message.
    public static func displayTitle(_ title: String?) -> String? {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        for prefix in ["New session - ", "Child session - "] where title.hasPrefix(prefix) {
            let rest = title.dropFirst(prefix.count)
            // An ISO timestamp follows: `YYYY-MM-DDT…`.
            if rest.count >= 11, rest.prefix(4).allSatisfy(\.isNumber), rest.dropFirst(10).first == "T" { return nil }
        }
        return title
    }
}

/// Reads recent sessions out of OpenCode's database.
///
/// The panel refreshes every ~2s, so the reader only opens the database when
/// `opencode.db` or its WAL has changed since the last read, and returns the
/// cached sessions otherwise. OpenCode writes the WAL on every streamed
/// token, so that's a read per refresh while it generates and none while
/// it's quiet. Not thread-safe: owned by `SessionListViewModel`, which runs
/// on the main actor.
public final class OpenCodeSessionReader: PolledSessionSource {
    public let databaseURL: URL
    /// Only sessions updated within this window are listed.
    public let window: TimeInterval
    public let limit: Int

    private var lastSignature: [Date?]?
    private var cached: [PolledSession]?
    private var lastLoggedError: String?
    /// How many times the database was opened. Tests use it to check the cache.
    private(set) var readCount = 0

    private static let log = Logger(subsystem: "app.seshctl", category: "opencode")

    public init(databaseURL: URL, window: TimeInterval = 14 * 24 * 3600, limit: Int = 20) {
        self.databaseURL = databaseURL
        self.window = window
        self.limit = limit
    }

    public convenience init(dataRoot: URL = OpenCode.dataRoot()) {
        self.init(databaseURL: OpenCode.databaseURL(dataRoot: dataRoot))
    }

    public var tool: SessionTool { .openCode }
    public var hostAppBundleId: String { OpenCode.bundleId }
    public var hostAppName: String { OpenCode.appName }

    /// The current sessions, newest activity first. Nil when the database doesn't
    /// exist or can't be read (a schema this doesn't understand included):
    /// callers must leave existing rows alone then.
    public func sessions(now: Date = Date()) -> [PolledSession]? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: databaseURL.path) else {
            lastSignature = nil
            cached = nil
            return nil
        }
        let signature = [databaseURL.path, databaseURL.path + "-wal"].map { path in
            (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
        if signature == lastSignature, let cached { return cached }
        do {
            readCount += 1
            let sessions = try read(since: now.addingTimeInterval(-window))
            lastSignature = signature
            cached = sessions
            lastLoggedError = nil
            return sessions
        } catch {
            // Logged once per distinct error, not on every 2s refresh.
            let description = String(describing: error)
            if description != lastLoggedError {
                lastLoggedError = description
                Self.log.error("reading \(self.databaseURL.path, privacy: .public) failed: \(description, privacy: .public)")
            }
            return nil
        }
    }

    /// One query: recent top-level, non-archived sessions, each joined to its
    /// newest `user` message and its newest `assistant` message (found
    /// through the `(session_id, type, seq)` index). Subagent sessions
    /// (`parent_id` set) are left out; they'd flood the list.
    ///
    /// The limit is applied in the inner select, before the joins. Applied
    /// after them, SQLite computed the messages and part text for every
    /// session in the window and then threw most away: 142 ms against 10 ms
    /// on a 600-session database, on the main thread, every 2s of a turn.
    ///
    /// The 20 are picked by the session's own activity columns (created,
    /// busy, idle), not `time_updated`: OpenCode rewrites idle sessions' rows
    /// (see `session(from:)`), and enough of those could push a session
    /// that's mid-turn out of the 20, deleting its row. `time_updated` only
    /// bounds the window, since it's never older than the others.
    func read(since: Date) throws -> [PolledSession] {
        let queue = try OpenCode.openReadOnly(databaseURL: databaseURL)
        return try queue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT s.id, s.directory, s.title, s.model,
                       s.time_created, s.time_updated, s.time_busy, s.time_idle,
                       u.seq AS user_seq, u.data AS user_data, u.time_updated AS user_updated,
                       a.seq AS assistant_seq, a.data AS assistant_data, a.time_updated AS assistant_updated,
                       \(OpenCode.textPartsSQL(sessionId: "s.id", messageId: "a.id")) AS assistant_text,
                       (SELECT MAX(p.time_updated) FROM session_part p
                         WHERE p.session_id = s.id AND p.message_id = a.id) AS parts_updated
                FROM (
                    SELECT * FROM session_v2
                    WHERE parent_id IS NULL AND time_archived IS NULL AND time_updated >= ?
                    ORDER BY MAX(time_created, COALESCE(time_busy, 0), COALESCE(time_idle, 0)) DESC
                    LIMIT ?) s
                LEFT JOIN session_message u ON u.id = (
                    SELECT id FROM session_message
                    WHERE session_id = s.id AND type = 'user' ORDER BY seq DESC LIMIT 1)
                LEFT JOIN session_message a ON a.id = (
                    SELECT id FROM session_message
                    WHERE session_id = s.id AND type = 'assistant' ORDER BY seq DESC LIMIT 1)
                """, arguments: [Int64(since.timeIntervalSince1970 * 1000), limit])
            return rows.compactMap(Self.session(from:)).sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    static func session(from row: Row) -> PolledSession? {
        guard let id: String = row["id"], OpenCode.isValidSessionId(id) else { return nil }
        let busy: Int64? = row["time_busy"]
        let idle: Int64? = row["time_idle"]
        // Activity is the conversation moving, not the session row being
        // written. `session_v2.time_updated` also moves when OpenCode touches
        // the row for its own reasons (desktop 2.4.4 bumped an untouched
        // session's hours after its last turn, leaving busy, idle and the
        // parts alone), and counting it marked the row unread and moved it
        // to the top. `time_created` is the floor for a session with no
        // messages yet. The session row isn't touched
        // on every streamed token, but the reply's parts are; taking the
        // newest of them keeps a long turn "working" for as long as it's
        // producing output, rather than timing out 10 minutes after it began.
        let rawCreated: Int64? = row["time_created"]
        let times: [Int64?] = [rawCreated, busy, idle, row["user_updated"], row["assistant_updated"], row["parts_updated"]]
        let updated = times.compactMap { $0 }.max() ?? 0
        let created = rawCreated ?? updated

        let userSeq: Int64? = row["user_seq"]
        let assistantSeq: Int64? = row["assistant_seq"]
        let ask = OpenCode.userText(fromData: row["user_data"])
        // A prompt newer than the last reply is still waiting for its
        // answer: show the prompt, not the reply to the one before it.
        var reply: String?
        if let assistantSeq, assistantSeq > (userSeq ?? -1) {
            reply = OpenCode.assistantText(partText: row["assistant_text"], messageData: row["assistant_data"])
        }
        let directory: String? = row["directory"]

        return PolledSession(
            id: id,
            title: OpenCode.displayTitle(row["title"]),
            model: OpenCode.modelId(fromJSON: row["model"]),
            directory: (directory?.isEmpty == false ? directory : nil) ?? OpenCode.appName,
            createdAt: OpenCode.date(fromMillis: created),
            updatedAt: OpenCode.date(fromMillis: updated),
            lastAsk: ask,
            lastReply: reply,
            isGenerating: (busy ?? 0) > (idle ?? 0)
        )
    }
}
