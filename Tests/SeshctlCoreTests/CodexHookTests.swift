import Foundation
import Testing

@testable import SeshctlCore

// MARK: - Test helpers

/// Walks up from this source file to find the repo root (the directory
/// containing `Package.swift`). Tests use this to locate `hooks/codex/*.sh`
/// without making assumptions about where the test process's CWD is.
private func repoRoot() -> URL {
    var url = URL(fileURLWithPath: #file)
    while url.path != "/" {
        url = url.deletingLastPathComponent()
        let candidate = url.appendingPathComponent("Package.swift")
        if FileManager.default.fileExists(atPath: candidate.path) {
            return url
        }
    }
    fatalError("could not find Package.swift walking up from \(#file)")
}

/// `jq` is required by every Codex hook script. macOS ships it at
/// `/usr/bin/jq`. Tests gate on its presence with a precondition rather than
/// silently passing — a missing `jq` would mean the hook scripts can't parse
/// the payload and the test would be meaningless.
private let jqPath = "/usr/bin/jq"

private func requireJQ() {
    precondition(FileManager.default.isExecutableFile(atPath: jqPath),
                 "jq missing at \(jqPath); test cannot proceed")
}

/// Per-test scratch directory. Caller is responsible for cleaning it up via
/// `cleanup(_:)` (typically in a `defer`).
private func makeTempDir() throws -> URL {
    let temp = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("seshctl-codex-hook-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    return temp
}

private func cleanup(_ temp: URL) {
    try? FileManager.default.removeItem(at: temp)
}

/// Writes a bash stub `seshctl-cli` into `dir` that records each argv token
/// on its own line in the file at `$SESHCTL_LOG`. One-arg-per-line keeps
/// argv values with spaces intact when the test reads them back.
private func writeSeshctlStub(in dir: URL) throws -> URL {
    let stub = dir.appendingPathComponent("seshctl-cli")
    let script = """
    #!/bin/bash
    for arg in "$@"; do
      printf '%s\\n' "$arg" >> "$SESHCTL_LOG"
    done
    """
    try Data(script.utf8).write(to: stub)
    try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                          ofItemAtPath: stub.path)
    return stub
}

/// Runs the named Codex hook script (e.g. `session-start.sh`) under bash
/// with `payload` piped on stdin and `SESHCTL_LOG` pointing at a fresh log
/// file inside `tempDir`. Returns the argv tokens recorded by the stub
/// (one per line). PATH is rebuilt to put the stub's dir first so
/// `seshctl-cli` resolves to the stub, never a real install.
private func runHook(
    named scriptName: String,
    payload: String,
    tempDir: URL
) throws -> [String] {
    let stubDir = tempDir.appendingPathComponent("bin")
    try FileManager.default.createDirectory(at: stubDir, withIntermediateDirectories: true)
    _ = try writeSeshctlStub(in: stubDir)

    let logFile = tempDir.appendingPathComponent("argv.log")
    // Pre-create the log so reads after an early-exit don't throw.
    FileManager.default.createFile(atPath: logFile.path, contents: Data())

    let hookScript = repoRoot()
        .appendingPathComponent("hooks/codex")
        .appendingPathComponent(scriptName)

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/bash")
    proc.arguments = [hookScript.path]

    proc.environment = [
        "PATH": "\(stubDir.path):/usr/bin:/bin",
        "SESHCTL_LOG": logFile.path,
    ]

    let inPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = Pipe()
    proc.standardError = Pipe()

    try proc.run()
    inPipe.fileHandleForWriting.write(Data(payload.utf8))
    try inPipe.fileHandleForWriting.close()
    proc.waitUntilExit()

    let data = try Data(contentsOf: logFile)
    guard let text = String(data: data, encoding: .utf8) else { return [] }
    // Trailing newline from `printf '%s\n'` produces an empty final element;
    // drop it so callers see only real argv tokens.
    return text.split(separator: "\n", omittingEmptySubsequences: false)
        .map(String.init)
        .filter { !$0.isEmpty }
}

@Suite("Codex hook scripts → seshctl-cli argv")
struct CodexHookTests {
    private func payload(transcriptPath: String?) throws -> String {
        let object: [String: Any] = [
            "session_id": "conv-a", "cwd": "/tmp/project", "prompt": "hello",
            "last_assistant_message": "done",
            "transcript_path": transcriptPath ?? NSNull(),
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    @Test("Hooks identify the conversation",
          arguments: ["session-start.sh", "user-prompt.sh", "stop.sh"])
    func passesConversationId(script: String) throws {
        requireJQ()
        let temp = try makeTempDir()
        defer { cleanup(temp) }

        let argv = try runHook(
            named: script, payload: try payload(transcriptPath: "/tmp/rollout.jsonl"), tempDir: temp)

        let flag = try #require(argv.firstIndex(of: "--conversation-id"))
        #expect(argv[flag + 1] == "conv-a")
        #expect(argv.contains("--pid"))
    }

    // The ChatGPT app runs unsaved conversations to suggest the next message.
    @Test("Hooks ignore conversations Codex isn't saving",
          arguments: ["session-start.sh", "user-prompt.sh", "stop.sh"])
    func ignoresUnsavedConversations(script: String) throws {
        requireJQ()
        let temp = try makeTempDir()
        defer { cleanup(temp) }

        let argv = try runHook(
            named: script, payload: try payload(transcriptPath: nil), tempDir: temp)

        #expect(argv.isEmpty)
    }
}
