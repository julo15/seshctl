import Foundation

/// Runs the hook scripts against a stub `seshctl-cli` that records its argv.
enum HookTestSupport {
    /// Walks up from this source file to find the repo root (the directory
    /// containing `Package.swift`). Tests use this to locate `hooks/<tool>/*.sh`
    /// without making assumptions about where the test process's CWD is.
    static func repoRoot() -> URL {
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

    /// `jq` is required by the hook scripts. macOS ships it at
    /// `/usr/bin/jq`. Tests gate on its presence with a precondition rather than
    /// silently passing — a missing `jq` would mean the hook scripts can't parse
    /// the payload and the test would be meaningless.
    private static let jqPath = "/usr/bin/jq"

    static func requireJQ() {
        precondition(FileManager.default.isExecutableFile(atPath: jqPath),
                     "jq missing at \(jqPath); test cannot proceed")
    }

    /// Per-test scratch directory. Caller is responsible for cleaning it up via
    /// `cleanup(_:)` (typically in a `defer`).
    static func makeTempDir() throws -> URL {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("seshctl-hook-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        return temp
    }

    static func cleanup(_ temp: URL) {
        try? FileManager.default.removeItem(at: temp)
    }

    /// Writes a bash stub `seshctl-cli` into `dir` that records each argv token
    /// on its own line in the file at `$SESHCTL_LOG`. One-arg-per-line keeps
    /// argv values with spaces intact when the test reads them back.
    static func writeSeshctlStub(in dir: URL) throws -> URL {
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

    /// Runs `hooks/<folder>/<named>` (e.g. `cursor`, `session-start.sh`) under bash
    /// with `payload` piped on stdin and `SESHCTL_LOG` pointing at a fresh log
    /// file inside `tempDir`. Returns the argv tokens recorded by the stub
    /// (one per line). `extraEnv` adds/overrides env vars (e.g. set or omit
    /// `CURSOR_PROJECT_DIR`). PATH is rebuilt to put the stub's dir first so
    /// `seshctl-cli` resolves to the stub, never a real install.
    static func runHook(
        in folder: String,
        named scriptName: String,
        payload: String,
        tempDir: URL,
        extraEnv: [String: String] = [:]
    ) throws -> [String] {
        let stubDir = tempDir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: stubDir, withIntermediateDirectories: true)
        _ = try writeSeshctlStub(in: stubDir)

        let logFile = tempDir.appendingPathComponent("argv.log")
        // Pre-create the log so reads after an early-exit don't throw.
        FileManager.default.createFile(atPath: logFile.path, contents: Data())

        let hookScript = repoRoot()
            .appendingPathComponent("hooks/\(folder)")
            .appendingPathComponent(scriptName)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [hookScript.path]

        var env: [String: String] = [
            "PATH": "\(stubDir.path):/usr/bin:/bin",
            "SESHCTL_LOG": logFile.path,
        ]
        for (k, v) in extraEnv {
            env[k] = v
        }
        proc.environment = env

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
}
