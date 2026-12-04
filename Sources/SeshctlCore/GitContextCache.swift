import Foundation

/// Caches `GitContext.detect` per directory for polled tools.
///
/// Hook-fed rows get their repo and branch from `seshctl-cli`, which runs
/// `git` when a hook fires. Polled rows (OpenCode) have no hook, so their
/// reader looks the folder up itself. Without the repo name a row gets no
/// repo color and isn't grouped with other tools' rows for the same repo.
///
/// `detect` starts up to three `git` processes, and readers run on the main
/// thread, so each directory is looked up at most once per `ttl`. The TTL
/// bounds how stale a branch can get after a checkout. Not thread-safe:
/// owned by a reader on the main actor.
public final class GitContextCache {
    public let ttl: TimeInterval
    private let detect: (String) -> GitContext
    private var entries: [String: (context: GitContext, checkedAt: Date)] = [:]

    public init(ttl: TimeInterval = 60, detect: @escaping (String) -> GitContext = GitContext.detect(directory:)) {
        self.ttl = ttl
        self.detect = detect
    }

    /// The directory's repo and branch, or nil when it isn't an absolute
    /// path to an existing directory (a reader's app-name fallback, or a
    /// deleted folder), so no `git` runs for it.
    public func context(for directory: String, now: Date = Date()) -> GitContext? {
        guard directory.hasPrefix("/") else { return nil }
        if let entry = entries[directory], now.timeIntervalSince(entry.checkedAt) < ttl {
            return entry.context
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            entries[directory] = nil
            return nil
        }
        let context = detect(directory)
        entries[directory] = (context, now)
        return context
    }
}
