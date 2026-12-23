import Foundation
import Testing

@testable import SeshctlCore
@testable import seshctl_cli

@Suite("Codex updates in a shared process")
struct CodexUpdateTests {
    private static let serverArgs = "-c a=true app-server --analytics-default-enabled"
    private static let pid = 1234

    private func run(
        _ db: SeshctlDatabase, launchArgs: String? = serverArgs, _ arguments: String...
    ) throws {
        let command = try Update.parse(["--tool", "codex", "--skip-git"] + arguments)
        try command.update(db, pid: Self.pid, launchArgs: launchArgs) { _ in
            ("com.openai.codex", "ChatGPT")
        }
    }

    private func start(_ db: SeshctlDatabase, _ conversationId: String) throws -> Session {
        try db.startSession(
            tool: .codex, directory: "/tmp", pid: Self.pid, conversationId: conversationId,
            sharedProcess: true)
    }

    @Test("A prompt in another conversation gets its own row")
    func promptKeepsOtherRow() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try start(db, "conv-a")

        try run(db, "--conversation-id", "conv-b", "--status", "working", "--ask", "hi")

        #expect(try db.getSession(id: first.id)?.conversationId == "conv-a")
        let second = try #require(try db.findActiveSession(conversationId: "conv-b", tool: .codex))
        #expect(second.id != first.id)
        #expect(second.hostAppBundleId == "com.openai.codex")
        #expect(second.launchArgs == Self.serverArgs)
    }

    @Test("An update fills in launch args and host app missing from an older row")
    func updateBackfillsRow() throws {
        let db = try SeshctlDatabase.temporary()
        let old = try start(db, "conv-a")

        try run(db, "--conversation-id", "conv-a", "--status", "working")

        let row = try #require(try db.getSession(id: old.id))
        #expect(row.launchArgs == Self.serverArgs)
        #expect(row.hostAppBundleId == "com.openai.codex")
    }

    @Test("A finished turn doesn't bring back a removed row; the next prompt does")
    func finishedTurnLeavesRemovedRowGone() throws {
        let db = try SeshctlDatabase.temporary()
        let row = try start(db, "conv-a")
        try db.endSession(id: row.id, status: .stale)

        try run(db, "--conversation-id", "conv-a", "--status", "idle", "--reply", "done", "--turn-ended")
        #expect(try db.listSessions().count == 1)

        try run(db, "--conversation-id", "conv-a", "--status", "working", "--ask", "again")
        #expect(try db.findActiveSession(conversationId: "conv-a", tool: .codex)?.lastAsk == "again")
    }

    @Test("A finished turn updates its own row")
    func finishedTurnUpdatesOwnRow() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try start(db, "conv-a")
        let second = try start(db, "conv-b")

        try run(db, "--conversation-id", "conv-b", "--status", "idle", "--reply", "done", "--turn-ended")

        #expect(try db.getSession(id: first.id)?.lastReply == nil)
        #expect(try db.getSession(id: second.id)?.lastReply == "done")
    }

    @Test("In an unshared process, a late finished turn leaves the new conversation's row alone")
    func lateFinishedTurnUnshared() throws {
        let db = try SeshctlDatabase.temporary()
        let current = try db.startSession(
            tool: .codex, directory: "/tmp", pid: Self.pid, conversationId: "conv-b")

        try run(db, launchArgs: nil, "--conversation-id", "conv-a", "--status", "idle", "--reply", "late", "--turn-ended")

        let row = try #require(try db.getSession(id: current.id))
        #expect(row.conversationId == "conv-b")
        #expect(row.lastReply == nil)
        #expect(try db.listSessions().count == 1)
    }

    @Test("In an unshared process with no row, a finished turn still creates one")
    func finishedTurnCreatesRowUnshared() throws {
        let db = try SeshctlDatabase.temporary()
        try run(db, launchArgs: nil, "--conversation-id", "conv-a", "--status", "idle", "--turn-ended")
        #expect(try db.findActiveSession(conversationId: "conv-a", tool: .codex) != nil)
    }
}
