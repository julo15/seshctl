import Foundation

/// Codex's app-server: one process that runs many conversations. The ChatGPT
/// desktop app starts one, and the Codex TUI uses one through its daemon.
/// Hooks record the server's PID, so that PID doesn't identify a session.
public enum CodexAppServer {
    /// Codex's global options that take a value as a separate argument
    /// (`codex --help`). Their values must not be read as the subcommand.
    private static let valueOptions: Set<Substring> = [
        "-c", "--config", "--enable", "--disable", "--remote",
        "--remote-auth-token-env", "--env", "-i", "--image", "-m", "--model",
        "--local-provider", "-p", "--profile", "-s", "--sandbox", "-C", "--cd",
        "--add-dir", "-a", "--ask-for-approval",
    ]

    /// Whether a process's launch args (binary name stripped) run Codex's
    /// `app-server` subcommand: the first argument that isn't an option or an
    /// option's value. A prompt that mentions "app-server" doesn't match.
    /// The args come from `ps`, which drops quoting, so an option value with
    /// spaces before the subcommand would be misread.
    public static func matches(tool: SessionTool, launchArgs: String?) -> Bool {
        guard tool == .codex, let launchArgs else { return false }
        var tokens = launchArgs.split(separator: " ")[...]
        while let token = tokens.popFirst() {
            if valueOptions.contains(token) {
                _ = tokens.popFirst()
            } else if !token.hasPrefix("-") {
                // A prompt can start with the word too: `codex "app-server is slow"`.
                return token == "app-server" && (tokens.first?.hasPrefix("-") ?? true)
            }
        }
        return false
    }
}
