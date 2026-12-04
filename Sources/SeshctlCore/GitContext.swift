import Foundation

public struct GitContext: Sendable, Equatable {
    public let repoName: String?
    public let branch: String?

    public init(repoName: String? = nil, branch: String? = nil) {
        self.repoName = repoName
        self.branch = branch
    }

    /// Each `git` call is killed after `timeout` seconds (a folder on a hung
    /// network volume would otherwise block the caller forever) and counts
    /// as failed.
    public static func detect(directory: String, timeout: TimeInterval = 2) -> GitContext {
        let repoName = resolveRepoName(directory: directory, timeout: timeout)
        let branch = resolveBranch(directory: directory, timeout: timeout)
        return GitContext(repoName: repoName, branch: branch)
    }

    // MARK: - Private

    private static func resolveRepoName(directory: String, timeout: TimeInterval) -> String? {
        if let remoteURL = runGit(directory: directory, arguments: ["remote", "get-url", "origin"], timeout: timeout) {
            return parseRepoName(from: remoteURL)
        }
        if let toplevel = runGit(directory: directory, arguments: ["rev-parse", "--show-toplevel"], timeout: timeout) {
            return URL(fileURLWithPath: toplevel).lastPathComponent
        }
        return nil
    }

    private static func resolveBranch(directory: String, timeout: TimeInterval) -> String? {
        guard let branch = runGit(directory: directory, arguments: ["rev-parse", "--abbrev-ref", "HEAD"], timeout: timeout) else {
            return nil
        }
        return branch == "HEAD" ? nil : branch
    }

    static func parseRepoName(from remoteURL: String) -> String? {
        let url = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return nil }

        let lastComponent: String
        if url.contains("://") {
            // HTTPS: https://github.com/user/seshctl.git
            guard let parsed = URL(string: url) else { return nil }
            lastComponent = parsed.lastPathComponent
        } else {
            // SSH: git@github.com:user/seshctl.git
            lastComponent = String(url.split(separator: "/").last ?? "")
        }

        guard !lastComponent.isEmpty else { return nil }

        if lastComponent.hasSuffix(".git") {
            return String(lastComponent.dropLast(4))
        }
        return lastComponent
    }

    private static func runGit(directory: String, arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory] + arguments
        process.standardError = FileHandle.nullDevice

        let pipe = Pipe()
        process.standardOutput = pipe

        // The output is one short line, far below the pipe's buffer, so
        // waiting before reading can't deadlock.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }

        guard process.terminationStatus == 0 else { return nil }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8) else { return nil }

        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
