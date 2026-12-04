import Foundation
import Testing

@testable import SeshctlCore

@Suite("GitContextCache")
@MainActor
struct GitContextCacheTests {
    private static let start = Date(timeIntervalSince1970: 1_000)

    /// A cache whose lookups resolve inline from `results`, in order. A nil
    /// result stands for a failed lookup (folder gone, `git` failed).
    @MainActor
    private final class Inline {
        var results: [GitContext?]
        var directories: [String] = []
        init(_ results: [GitContext?]) { self.results = results }
        func cache(ttl: TimeInterval = 60) -> GitContextCache {
            GitContextCache(ttl: ttl) { [self] directory, done in
                directories.append(directory)
                done(results.isEmpty ? nil : results.removeFirst())
            }
        }
    }

    private static let main = GitContext(repoName: "assistant", branch: "main")
    private static let feature = GitContext(repoName: "assistant", branch: "feature")

    private func makeDirectory() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gitctx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @Test("a folder is looked up once within the TTL")
    func cachesWithinTTL() {
        let inline = Inline([Self.main])
        let cache = inline.cache()
        #expect(cache.context(for: "/repo", now: Self.start) == Self.main)
        #expect(cache.context(for: "/repo", now: Self.start.addingTimeInterval(59.999)) == Self.main)
        #expect(cache.lookupCount == 1)
    }

    @Test("at exactly the TTL the folder is looked up again, picking up a new branch")
    func refreshesAtTTL() {
        let inline = Inline([Self.main, Self.feature])
        let cache = inline.cache()
        _ = cache.context(for: "/repo", now: Self.start)
        #expect(cache.context(for: "/repo", now: Self.start.addingTimeInterval(60)) == Self.feature)
        #expect(cache.lookupCount == 2)
    }

    @Test("a zero TTL looks the folder up every time and still returns the result")
    func zeroTTL() {
        let inline = Inline([Self.main, Self.feature])
        let cache = inline.cache(ttl: 0)
        #expect(cache.context(for: "/repo", now: Self.start) == Self.main)
        #expect(cache.context(for: "/repo", now: Self.start) == Self.feature)
        #expect(cache.lookupCount == 2)
    }

    @Test("folders not asked about for 10 TTLs are forgotten")
    func prunesOldFolders() {
        let inline = Inline([Self.main, nil, nil])
        let cache = inline.cache(ttl: 60)
        _ = cache.context(for: "/old", now: Self.start)
        _ = cache.context(for: "/new", now: Self.start.addingTimeInterval(600))
        // /old was dropped, so its failed lookup has nothing to keep.
        #expect(cache.context(for: "/old", now: Self.start.addingTimeInterval(601)) == nil)
    }

    @Test("each folder is looked up separately")
    func perDirectory() {
        let inline = Inline([Self.main, GitContext(repoName: "seshctl", branch: "main")])
        let cache = inline.cache()
        #expect(cache.context(for: "/a", now: Self.start)?.repoName == "assistant")
        #expect(cache.context(for: "/b", now: Self.start)?.repoName == "seshctl")
        #expect(inline.directories == ["/a", "/b"])
    }

    @Test("a failed lookup keeps the folder's last known repo")
    func failedLookupKeepsLastKnown() {
        let inline = Inline([Self.main, nil])
        let cache = inline.cache()
        _ = cache.context(for: "/repo", now: Self.start)
        #expect(cache.context(for: "/repo", now: Self.start.addingTimeInterval(61)) == Self.main)
        // The failure still counts as a check: no retry until the TTL passes.
        _ = cache.context(for: "/repo", now: Self.start.addingTimeInterval(62))
        #expect(cache.lookupCount == 2)
    }

    @Test("an app-name fallback or a relative path is never looked up")
    func skipsRelativePaths() {
        let inline = Inline([Self.main])
        let cache = inline.cache()
        #expect(cache.context(for: "OpenCode", now: Self.start) == nil)
        #expect(cache.context(for: "relative/path", now: Self.start) == nil)
        #expect(cache.lookupCount == 0)
    }

    @Test("nothing is returned until a background lookup lands, and only one runs at a time")
    func pendingLookup() {
        var pending: [@MainActor @Sendable (GitContext?) -> Void] = []
        let cache = GitContextCache { _, done in pending.append(done) }
        #expect(cache.context(for: "/repo", now: Self.start) == nil)
        #expect(cache.context(for: "/repo", now: Self.start) == nil)
        #expect(cache.lookupCount == 1)
        pending.removeFirst()(Self.main)
        #expect(cache.context(for: "/repo", now: Self.start) == Self.main)
    }

    @Test("the production lookup delivers off-main results back on the main actor")
    func backgroundLookupDelivers() async throws {
        let dir = try makeDirectory()
        try Self.makeRepo(at: dir, branch: "feat")
        let cache = GitContextCache()
        #expect(cache.context(for: dir) == nil)
        for _ in 0..<500 where cache.context(for: dir) == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(cache.context(for: dir) == GitContext(repoName: "assistant", branch: "feat"))
    }

    @Test("detectIfDirectory reads a real repo's origin name and branch")
    func realRepo() throws {
        let dir = try makeDirectory()
        try Self.makeRepo(at: dir, branch: "feat")
        let context = try #require(GitContextCache.detectIfDirectory(dir))
        #expect(context.repoName == "assistant")
        #expect(context.branch == "feat")
    }

    @Test("detectIfDirectory is nil for a missing folder, a file, or a folder outside git")
    func detectIfDirectoryRejects() throws {
        let dir = try makeDirectory()
        let file = dir + "/file.txt"
        FileManager.default.createFile(atPath: file, contents: Data())
        #expect(GitContextCache.detectIfDirectory("/nonexistent-\(UUID().uuidString)") == nil)
        #expect(GitContextCache.detectIfDirectory(file) == nil)
        #expect(GitContextCache.detectIfDirectory(dir) == nil)
    }

    /// `git init` with an `origin` remote named assistant and one commit on `branch`.
    private static func makeRepo(at dir: String, branch: String) throws {
        func git(_ args: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", dir] + args
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "git \(args.joined(separator: " ")) failed")
        }
        try git("init", "-q")
        try git("remote", "add", "origin", "git@github.com:someone/assistant.git")
        try git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "init")
        try git("checkout", "-q", "-b", branch)
    }
}
