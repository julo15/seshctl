import Foundation

/// Looks up the git repo and branch of polled sessions' folders without
/// blocking the main thread.
///
/// Hook-fed rows get their repo and branch from `seshctl-cli`, which runs
/// `git` when a hook fires. Polled rows (OpenCode, and Open WebUI chats with a
/// working directory) have no hook, so `SessionListViewModel` asks this cache
/// on every refresh. Without the repo name a row gets no repo color and isn't
/// grouped with other tools' rows for the same repo.
///
/// `context(for:)` never waits: it returns the folder's last known value (nil
/// at first) and, when that value is missing or older than `ttl`, starts a
/// lookup. Production lookups (`backgroundLookup`) run `git` on a background
/// queue with a per-call timeout and deliver the result on the main actor, so
/// the next refresh picks it up. Because the view model asks on every refresh,
/// a branch switch shows up within about `ttl`. One lookup per folder is in
/// flight at a time.
///
/// A lookup that yields nothing (the folder is gone, `git` failed or timed
/// out) keeps the folder's previous value, so a row doesn't lose its color.
@MainActor
public final class GitContextCache {
    /// Runs a lookup for an absolute directory and calls `done` on the main
    /// actor with the result, or nil when nothing could be read. Called on
    /// the main actor; it must not block (start the work elsewhere).
    public typealias Lookup = @MainActor (_ directory: String, _ done: @escaping @MainActor @Sendable (GitContext?) -> Void) -> Void

    public let ttl: TimeInterval
    private let lookup: Lookup
    private var entries: [String: (context: GitContext?, checkedAt: Date)] = [:]
    private var inFlight: Set<String> = []

    /// How many lookups have started. Tests use it.
    public private(set) var lookupCount = 0

    public init(ttl: TimeInterval = 60, lookup: @escaping Lookup = GitContextCache.backgroundLookup()) {
        self.ttl = ttl
        self.lookup = lookup
    }

    /// The folder's last known repo and branch. Starts a lookup when there's
    /// none yet or it's older than `ttl`. Nil for paths that aren't absolute
    /// (a reader's app-name fallback), which are never looked up.
    public func context(for directory: String, now: Date = Date()) -> GitContext? {
        guard directory.hasPrefix("/") else { return nil }
        let entry = entries[directory]
        let isFresh = entry.map { now.timeIntervalSince($0.checkedAt) < ttl } ?? false
        if !isFresh, inFlight.insert(directory).inserted {
            lookupCount += 1
            lookup(directory) { [weak self] context in
                self?.store(context, for: directory, at: now)
            }
        }
        // Read after starting: an inline lookup (tests) has already stored.
        return entries[directory]?.context
    }

    private func store(_ context: GitContext?, for directory: String, at checkedAt: Date) {
        inFlight.remove(directory)
        let kept = context ?? entries[directory]?.context
        entries[directory] = (kept, checkedAt)
        // Forget folders nobody has asked about for a while. Never the one
        // just stored: with a TTL of 0 the age test alone would drop it.
        entries = entries.filter { $0.key == directory || checkedAt.timeIntervalSince($0.value.checkedAt) < 10 * ttl }
    }

    /// The production lookup: `git` on a utility-priority queue, each call
    /// killed after `timeout`. The directory check runs there too, since a
    /// stat on a dead network mount can block.
    public nonisolated static func backgroundLookup(timeout: TimeInterval = 2) -> Lookup {
        { directory, done in
            DispatchQueue.global(qos: .utility).async {
                let context = detectIfDirectory(directory, timeout: timeout)
                Task { @MainActor in done(context) }
            }
        }
    }

    /// `GitContext.detect` for an existing directory; nil when the path isn't
    /// one, or when `git` found neither a repo nor a branch.
    public nonisolated static func detectIfDirectory(_ directory: String, timeout: TimeInterval = 2) -> GitContext? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            return nil
        }
        let context = GitContext.detect(directory: directory, timeout: timeout)
        return context.repoName == nil && context.branch == nil ? nil : context
    }
}
