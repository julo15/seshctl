import Foundation

/// One session of a polled tool, as the panel shows it.
///
/// Polled tools (Open WebUI, OpenCode) have no hooks: seshctl reads their own
/// database and mirrors each session into `sessions` with
/// `SeshctlDatabase.syncPolledSessions`. Each tool's reader maps its rows to
/// this value, so the sync and its rules exist once.
public struct PolledSession: Sendable, Equatable {
    /// The tool's own id for the session. Becomes the row's `conversation_id`.
    public var id: String
    /// A title fit for the headline, or nil when the tool has none yet.
    public var title: String?
    public var model: String?
    /// The row's folder. Never empty: readers fall back to the app's name, so
    /// tree mode doesn't group the rows under a blank header.
    public var directory: String
    public var createdAt: Date
    public var updatedAt: Date
    /// When the tool itself last counted the session as read, if it tracks that.
    public var lastReadAt: Date?
    public var lastAsk: String?
    public var lastReply: String?
    /// A reply is being generated.
    public var isGenerating: Bool
    /// The folder's git repo and branch. Readers leave them nil;
    /// `SessionListViewModel` fills them from `GitContextCache` before the
    /// sync. They give the row its repo color and tree group.
    public var gitRepoName: String?
    public var gitBranch: String?

    public init(
        id: String, title: String? = nil, model: String? = nil, directory: String,
        createdAt: Date, updatedAt: Date, lastReadAt: Date? = nil,
        lastAsk: String? = nil, lastReply: String? = nil, isGenerating: Bool = false,
        gitRepoName: String? = nil, gitBranch: String? = nil
    ) {
        self.id = id
        self.title = title
        self.model = model
        self.directory = directory
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastReadAt = lastReadAt
        self.lastAsk = lastAsk
        self.lastReply = lastReply
        self.isGenerating = isGenerating
        self.gitRepoName = gitRepoName
        self.gitBranch = gitBranch
    }

    /// A reply that hasn't finished after this long is treated as abandoned
    /// (the app quit mid-reply and never recorded the end).
    public static let generatingTimeout: TimeInterval = 10 * 60

    /// How long a session counts as active (idle) after its last activity.
    public static let activeWindow: TimeInterval = 60 * 60

    /// Working while a reply is generated, idle for `activeWindow` after the
    /// last activity, completed after that.
    public func sessionStatus(now: Date) -> SessionStatus {
        Self.sessionStatus(isGenerating: isGenerating, updatedAt: updatedAt, now: now)
    }

    public static func sessionStatus(isGenerating: Bool, updatedAt: Date, now: Date) -> SessionStatus {
        let age = now.timeIntervalSince(updatedAt)
        if isGenerating && age < generatingTimeout { return .working }
        return age < activeWindow ? .idle : .completed
    }
}

/// Reads a polled tool's sessions for `SessionListViewModel.refresh()` to
/// mirror into `sessions`. Implementations cache between changes, since the
/// panel asks every ~2s. Not thread-safe: the view model owns its sources and
/// calls them on the main actor.
public protocol PolledSessionSource: AnyObject {
    var tool: SessionTool { get }
    /// Stored on each row as its host app.
    var hostAppBundleId: String { get }
    var hostAppName: String { get }
    /// The current sessions, newest first. Nil when the tool's database is
    /// missing or can't be read: the caller must then leave existing rows
    /// alone, since a failed read isn't "every session was deleted".
    func sessions(now: Date) -> [PolledSession]?
}
