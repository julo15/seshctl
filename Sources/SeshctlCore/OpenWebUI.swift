import Foundation
import GRDB

/// Registry for the Open WebUI desktop app (`/Applications/Open WebUI.app`).
///
/// Open WebUI has no hooks, so seshctl reads its chats straight out of the
/// app's SQLite database (`OpenWebUIChatReader` for panel rows,
/// `OpenWebUIAdapter` for History search). Neither the chats nor the app
/// belong to `TerminalApp`: there's no shell, TTY or tab to match.
///
/// The desktop app registers no URL scheme, and its single-instance handler
/// only raises the window, so a chat can't be opened inside the app. A chat
/// is opened through the web UI the app serves locally instead:
/// `http://127.0.0.1:<port>/c/<chat id>`. Foundation + GRDB only.
public enum OpenWebUI {
    public static let bundleId = "com.openwebui.desktop"
    public static let appName = "Open WebUI"

    /// Port the desktop app serves the web UI on when its config doesn't
    /// say otherwise.
    public static let defaultPort = 8080

    /// Placeholder title Open WebUI gives a chat before it generates one.
    public static let placeholderTitle = "New Chat"

    /// The desktop app's data folder.
    public static var defaultAppSupportRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/open-webui", isDirectory: true)
    }

    /// `<root>/data/webui.db`.
    public static func databaseURL(appSupportRoot: URL) -> URL {
        appSupportRoot.appendingPathComponent("data/webui.db")
    }

    /// `http://127.0.0.1:<port>`, with the port from the desktop app's
    /// `config.json` (`localServer.port`), or `defaultPort` when the file is
    /// missing, unreadable or has no valid port.
    public static func baseURL(appSupportRoot: URL) -> URL {
        var port = defaultPort
        let configURL = appSupportRoot.appendingPathComponent("config.json")
        if let data = try? Data(contentsOf: configURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let server = json["localServer"] as? [String: Any],
           let configured = (server["port"] as? NSNumber)?.intValue,
           (1...65535).contains(configured) {
            port = configured
        }
        return URL(string: "http://127.0.0.1:\(port)")!
    }

    /// True for ids made only of ASCII letters, digits and `-` (Open WebUI
    /// uses UUIDs), at most 64 characters. Ids come from another app's
    /// database, so this gate runs before one is put into a URL.
    public static func isValidChatId(_ id: String) -> Bool {
        guard !id.isEmpty, id.unicodeScalars.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9", "-": return true
            default: return false
            }
        }
    }

    /// The web UI's page for a chat, or nil if the id fails `isValidChatId`.
    public static func chatURL(chatId: String, appSupportRoot: URL) -> URL? {
        guard isValidChatId(chatId) else { return nil }
        return baseURL(appSupportRoot: appSupportRoot).appendingPathComponent("c").appendingPathComponent(chatId)
    }

    /// URL scheme newer desktop builds register (`openwebui://c/<id>` opens a
    /// chat, `openwebui://open` just raises the app). Older builds don't
    /// register it, so callers check the handler first.
    public static let urlScheme = "openwebui"

    /// Deep link that raises the app without navigating.
    public static var openAppDeepLink: URL { URL(string: "\(urlScheme)://open")! }

    /// Deep link that opens a chat in the desktop app, or nil if the id fails
    /// `isValidChatId`. The app's parser rejects anything but this exact shape.
    public static func chatDeepLink(chatId: String) -> URL? {
        guard isValidChatId(chatId) else { return nil }
        return URL(string: "\(urlScheme)://c/\(chatId)")
    }

    /// A chat title fit for a headline: trimmed, and nil when it's blank or
    /// still `placeholderTitle`.
    public static func displayTitle(_ title: String?) -> String? {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, title != placeholderTitle else { return nil }
        return title
    }

    /// Open the database read-only. Open WebUI runs it in WAL mode and keeps
    /// writing while we read; a read-only connection never takes a write lock
    /// and never checkpoints the app's WAL.
    public static func openReadOnly(databaseURL: URL) throws -> DatabaseQueue {
        var config = Configuration()
        config.readonly = true
        config.label = "open-webui"
        return try DatabaseQueue(path: databaseURL.path, configuration: config)
    }

    /// The text of a `chat_message.content` value. Open WebUI stores it as
    /// JSON: usually a JSON string, sometimes an array of parts
    /// (`[{"type": "text", "text": …}, {"type": "image_url", …}]`). Plain,
    /// non-JSON text is returned as-is. Returns nil when there's no text.
    public static func messageText(fromContent raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let text: String
        if let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            switch json {
            case let string as String:
                text = string
            case let parts as [Any]:
                text = parts.compactMap { part -> String? in
                    if let string = part as? String { return string }
                    guard let dict = part as? [String: Any] else { return nil }
                    if let type = dict["type"] as? String, type != "text" { return nil }
                    return dict["text"] as? String
                }.joined(separator: "\n")
            default:
                return nil
            }
        } else {
            text = raw
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// Open WebUI writes epoch seconds, but some columns in some versions have
    /// held milliseconds or nanoseconds. Normalises any of them to a `Date`.
    public static func date(fromEpoch value: Int64) -> Date {
        var seconds = Double(value)
        while seconds > 1e11 { seconds /= 1000 }
        return Date(timeIntervalSince1970: seconds)
    }
}

/// One Open WebUI chat, as the panel shows it.
public struct OpenWebUIChat: Sendable, Equatable {
    public var id: String
    public var title: String?
    /// Model of the current reply, else the chat's first selected model.
    public var model: String?
    public var workingDirectory: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var lastReadAt: Date?
    public var lastAsk: String?
    public var lastReply: String?
    /// The current reply is still streaming.
    public var isGenerating: Bool

    public init(
        id: String, title: String? = nil, model: String? = nil, workingDirectory: String? = nil,
        createdAt: Date, updatedAt: Date, lastReadAt: Date? = nil,
        lastAsk: String? = nil, lastReply: String? = nil, isGenerating: Bool = false
    ) {
        self.id = id
        self.title = title
        self.model = model
        self.workingDirectory = workingDirectory
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastReadAt = lastReadAt
        self.lastAsk = lastAsk
        self.lastReply = lastReply
        self.isGenerating = isGenerating
    }

    public static let generatingTimeout = PolledSession.generatingTimeout
    public static let activeWindow = PolledSession.activeWindow

    /// Working while a reply streams, idle for `activeWindow` after the last
    /// activity, completed after that.
    public func sessionStatus(now: Date) -> SessionStatus {
        PolledSession.sessionStatus(isGenerating: isGenerating, updatedAt: updatedAt, now: now)
    }

    /// The headline: the chat's title, unless it's still the placeholder.
    public var displayTitle: String? { OpenWebUI.displayTitle(title) }

    /// Where the row's folder label comes from: the chat's working directory
    /// when it has one, else the app's name (so tree mode groups the chats
    /// under "Open WebUI" rather than an empty name).
    public var sessionDirectory: String {
        if let workingDirectory, !workingDirectory.isEmpty { return workingDirectory }
        return OpenWebUI.appName
    }

    /// The tool-neutral form `syncPolledSessions` writes.
    public var polledSession: PolledSession {
        PolledSession(
            id: id, title: displayTitle, model: model, directory: sessionDirectory,
            createdAt: createdAt, updatedAt: updatedAt, lastReadAt: lastReadAt,
            lastAsk: lastAsk, lastReply: lastReply, isGenerating: isGenerating)
    }
}

/// Reads recent chats out of the Open WebUI desktop app's database.
///
/// The panel refreshes every ~2s, so the reader only opens the database when
/// `webui.db` or its WAL has changed since the last read, and returns the
/// cached chats otherwise. Not thread-safe: owned by `SessionListViewModel`,
/// which runs on the main actor.
public final class OpenWebUIChatReader: PolledSessionSource {
    public let databaseURL: URL
    /// Only chats updated within this window are listed.
    public let window: TimeInterval
    public let limit: Int

    private var lastSignature: [Date?]?
    private var cached: [OpenWebUIChat]?

    public init(databaseURL: URL, window: TimeInterval = 14 * 24 * 3600, limit: Int = 20) {
        self.databaseURL = databaseURL
        self.window = window
        self.limit = limit
    }

    public convenience init(appSupportRoot: URL = OpenWebUI.defaultAppSupportRoot) {
        self.init(databaseURL: OpenWebUI.databaseURL(appSupportRoot: appSupportRoot))
    }

    /// The current chats, newest first. Nil when the database doesn't exist
    /// or can't be read: callers must leave existing rows alone then, since a
    /// transient failure isn't the same as "every chat was deleted".
    public func chats(now: Date = Date()) -> [OpenWebUIChat]? {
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
            let chats = try read(since: now.addingTimeInterval(-window))
            lastSignature = signature
            cached = chats
            return chats
        } catch {
            return nil
        }
    }

    public var tool: SessionTool { .openWebUI }
    public var hostAppBundleId: String { OpenWebUI.bundleId }
    public var hostAppName: String { OpenWebUI.appName }

    public func sessions(now: Date) -> [PolledSession]? {
        chats(now: now)?.map(\.polledSession)
    }

    /// One query: recent non-archived chats joined to the current leaf
    /// message (`current_message_id`) and its parent, which give the last
    /// ask, the last reply, the model and whether a reply is streaming.
    ///
    /// `chat_message.id` is `<chat id>-<message id>` (server 0.13.5), but
    /// `current_message_id` and `parent_id` hold the bare message id, so the
    /// joins try the prefixed form first and the bare one second.
    func read(since: Date) throws -> [OpenWebUIChat] {
        let queue = try OpenWebUI.openReadOnly(databaseURL: databaseURL)
        return try queue.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id, c.title, c.created_at, c.updated_at, c.last_read_at,
                       CASE WHEN json_valid(c.chat) THEN json_extract(c.chat, '$.models[0]') END AS chat_model,
                       CASE WHEN json_valid(c.chat) THEN json_extract(c.chat, '$.working_directory') END AS working_directory,
                       leaf.role AS leaf_role, leaf.content AS leaf_content,
                       leaf.model_id AS leaf_model, leaf.done AS leaf_done,
                       leaf.updated_at AS leaf_updated_at,
                       parent.role AS parent_role, parent.content AS parent_content
                FROM chat c
                LEFT JOIN chat_message leaf
                       ON leaf.id IN (c.id || '-' || c.current_message_id, c.current_message_id)
                LEFT JOIN chat_message parent
                       ON parent.id IN (c.id || '-' || leaf.parent_id, leaf.parent_id)
                WHERE COALESCE(c.archived, 0) = 0 AND c.updated_at >= ?
                ORDER BY MAX(c.updated_at, COALESCE(leaf.updated_at, 0)) DESC
                LIMIT ?
                """, arguments: [Int64(since.timeIntervalSince1970), limit])
            return rows.compactMap(Self.chat(from:))
        }
    }

    static func chat(from row: Row) -> OpenWebUIChat? {
        guard let id: String = row["id"], OpenWebUI.isValidChatId(id) else { return nil }
        // A finished reply updates its message, not the chat: the chat's
        // `updated_at` lagged the reply by up to ~100s in real databases.
        let updated: Int64 = max(row["updated_at"] ?? 0, row["leaf_updated_at"] ?? 0)
        let created: Int64 = row["created_at"] ?? updated
        let lastRead: Int64? = row["last_read_at"]
        let leafRole: String? = row["leaf_role"]
        let parentRole: String? = row["parent_role"]
        let leafText = OpenWebUI.messageText(fromContent: row["leaf_content"])
        let parentText = OpenWebUI.messageText(fromContent: row["parent_content"])

        var ask: String?
        var reply: String?
        if leafRole == "assistant" {
            reply = leafText
            if parentRole == "user" { ask = parentText }
        } else if leafRole == "user" {
            ask = leafText
        }
        let done: Bool? = row["leaf_done"]
        let leafModel: String? = row["leaf_model"]
        let chatModel: String? = row["chat_model"]
        let model = [leafModel, chatModel].compactMap { $0 }.first { !$0.isEmpty }

        return OpenWebUIChat(
            id: id,
            title: row["title"],
            model: model,
            workingDirectory: row["working_directory"],
            createdAt: OpenWebUI.date(fromEpoch: created),
            updatedAt: OpenWebUI.date(fromEpoch: updated),
            lastReadAt: lastRead.map(OpenWebUI.date(fromEpoch:)),
            lastAsk: ask,
            lastReply: reply,
            isGenerating: leafRole == "assistant" && done != true
        )
    }
}
