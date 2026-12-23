import Foundation
import GRDB

/// A thread indexed by the desktop app on behalf of another machine.
/// No local PID, transcript, or reliable turn status exists for these rows.
public struct RemoteCodexThread: Identifiable, Sendable, Equatable {
    public static let desktopBundleId = "com.openai.codex"

    public let id: String
    public let title: String
    public let folder: String?
    public let branch: String?
    public let updatedAt: Date
    public let url: URL
    public let isRecent: Bool

    fileprivate init?(row: Row, now: Date) {
        let host: String = row["host_id"]
        let thread: String = row["thread_id"]
        guard !host.isEmpty, UUID(uuidString: thread) != nil else { return nil }
        var link = URLComponents()
        link.scheme = "codex"
        link.host = "threads"
        link.path = "/" + thread
        link.queryItems = [URLQueryItem(name: "hostId", value: host)]
        guard let url = link.url else { return nil }
        self.url = url
        id = "codex:\(host):\(thread)"
        let cwd: String? = row["cwd"]
        folder = cwd?.split(separator: "/").last.map(String.init)
        branch = row["git_branch"]
        let name: String = row["display_title"]
        title = name.isEmpty ? (branch ?? folder ?? "Remote Codex") : name
        updatedAt = Date(timeIntervalSince1970: row["activity"])
        isRecent = now.timeIntervalSince(updatedAt) < 3600
    }
}

public struct RemoteCodexReader {
    private let paths: [String]

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                codexHome: String? = ProcessInfo.processInfo.environment["CODEX_HOME"]) {
        // LaunchServices doesn't generally inherit CODEX_HOME from the shell.
        let candidates: [String]
        if let codexHome, !codexHome.isEmpty {
            candidates = [codexHome]
        } else {
            candidates = [".agents", ".codex"]
        }
        paths = candidates.map {
            URL(fileURLWithPath: $0, relativeTo: home).appendingPathComponent("sqlite/codex.db").path
        }
    }

    public func read(now: Date = Date()) throws -> [RemoteCodexThread] {
        // The desktop app can create its first catalog while Seshctl is running.
        guard let path = paths.first(where: { FileManager.default.fileExists(atPath: $0) }) else { return [] }
        var config = Configuration()
        config.readonly = true
        config.busyMode = .immediateError
        let queue = try DatabaseQueue(path: path, configuration: config)
        return try queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT host_id, thread_id, display_title, cwd, git_branch,
                       coalesce(nullif(source_recency_at, 0), source_updated_at) AS activity
                FROM local_thread_catalog JOIN local_thread_catalog_hosts USING (host_id)
                WHERE host_kind IN ('ssh', 'remote-control') AND missing_candidate = 0
                  AND source_kind IN ('cli', 'vscode')
                ORDER BY activity DESC, host_id, thread_id LIMIT 50
                """).compactMap { RemoteCodexThread(row: $0, now: now) }
        }
    }
}
