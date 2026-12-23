import Foundation
import Testing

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
        HookTestSupport.requireJQ()
        let temp = try HookTestSupport.makeTempDir()
        defer { HookTestSupport.cleanup(temp) }

        let argv = try HookTestSupport.runHook(
            in: "codex", named: script, payload: try payload(transcriptPath: "/tmp/rollout.jsonl"), tempDir: temp)

        let flag = try #require(argv.firstIndex(of: "--conversation-id"))
        #expect(argv[flag + 1] == "conv-a")
        #expect(argv.contains("--pid"))
        #expect(argv.contains("--turn-ended") == (script == "stop.sh"))
    }

    // The ChatGPT app runs unsaved conversations to suggest the next message.
    @Test("Hooks ignore conversations Codex isn't saving",
          arguments: ["session-start.sh", "user-prompt.sh", "stop.sh"])
    func ignoresUnsavedConversations(script: String) throws {
        HookTestSupport.requireJQ()
        let temp = try HookTestSupport.makeTempDir()
        defer { HookTestSupport.cleanup(temp) }

        let argv = try HookTestSupport.runHook(
            in: "codex", named: script, payload: try payload(transcriptPath: nil), tempDir: temp)

        #expect(argv.isEmpty)
    }
}
