import Foundation

/// Codex's app-server: one process that runs many conversations. The ChatGPT
/// desktop app starts one, and the Codex TUI uses one through its daemon.
/// Hooks record the server's PID, so that PID doesn't identify a session.
public enum CodexAppServer {
    /// Whether a process's launch args (binary name stripped) are
    /// `codex … app-server …`. The subcommand must be last or followed by a
    /// flag, so a prompt that mentions "app-server" doesn't match.
    public static func matches(tool: SessionTool, launchArgs: String?) -> Bool {
        guard tool == .codex, let launchArgs else { return false }
        let tokens = launchArgs.split(separator: " ")
        return tokens.indices.contains { index in
            guard tokens[index] == "app-server" else { return false }
            let next = index + 1
            return next == tokens.endIndex || tokens[next].hasPrefix("-")
        }
    }
}
