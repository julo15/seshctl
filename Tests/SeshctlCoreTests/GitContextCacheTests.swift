import Foundation
import Testing

@testable import SeshctlCore

@Suite("GitContextCache")
struct GitContextCacheTests {
    /// Counts `detect` calls and returns a fixed context.
    private final class Detector: @unchecked Sendable {
        var calls: [String] = []
        var context = GitContext(repoName: "assistant", branch: "main")
        func detect(_ directory: String) -> GitContext {
            calls.append(directory)
            return context
        }
    }

    private func makeDirectory() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gitctx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @Test("an existing directory is looked up once within the TTL")
    func cachesWithinTTL() throws {
        let dir = try makeDirectory()
        let detector = Detector()
        let cache = GitContextCache(ttl: 60, detect: detector.detect)
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(cache.context(for: dir, now: start)?.repoName == "assistant")
        #expect(cache.context(for: dir, now: start.addingTimeInterval(59))?.branch == "main")
        #expect(detector.calls == [dir])
    }

    @Test("after the TTL the directory is looked up again, picking up a new branch")
    func refreshesAfterTTL() throws {
        let dir = try makeDirectory()
        let detector = Detector()
        let cache = GitContextCache(ttl: 60, detect: detector.detect)
        let start = Date(timeIntervalSince1970: 1_000)
        _ = cache.context(for: dir, now: start)
        detector.context = GitContext(repoName: "assistant", branch: "feature")
        #expect(cache.context(for: dir, now: start.addingTimeInterval(61))?.branch == "feature")
        #expect(detector.calls.count == 2)
    }

    @Test("an app-name fallback, a relative path or a missing folder runs no git")
    func skipsNonDirectories() throws {
        let detector = Detector()
        let cache = GitContextCache(detect: detector.detect)
        let file = try makeDirectory() + "/file.txt"
        FileManager.default.createFile(atPath: file, contents: Data())
        #expect(cache.context(for: "OpenCode") == nil)
        #expect(cache.context(for: "relative/path") == nil)
        #expect(cache.context(for: "/nonexistent-\(UUID().uuidString)") == nil)
        #expect(cache.context(for: file) == nil)
        #expect(detector.calls.isEmpty)
    }

    @Test("the default detector finds a real repo's name")
    func realRepo() throws {
        // This test file lives inside the seshctl checkout.
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
        let context = try #require(GitContextCache().context(for: dir))
        #expect(context.repoName != nil)
    }
}
