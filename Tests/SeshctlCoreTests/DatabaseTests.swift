import Foundation
import GRDB
import Testing

@testable import SeshctlCore

@Suite("Database")
struct DatabaseTests {
    @Test("Creates database and runs migrations")
    func createDatabase() throws {
        let db = try SeshctlDatabase.temporary()
        let sessions = try db.listSessions()
        #expect(sessions.isEmpty)
    }

    @Test("Start creates a session")
    func startSession() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(tool: .claude, directory: "/tmp/test", pid: 1234)

        #expect(session.tool == .claude)
        #expect(session.directory == "/tmp/test")
        #expect(session.pid == 1234)
        #expect(session.status == .idle)
        #expect(!session.id.isEmpty)
    }

    // Hooks run as separate processes, so two can write at once. The desktop
    // app fires SessionStart and UserPromptSubmit in the same second; without
    // a busy timeout, start failed with SQLITE_BUSY and the session lost its
    // conversation id.
    @Test("Start waits for another process's write instead of failing")
    func startWaitsForConcurrentWriter() throws {
        let db = try SeshctlDatabase.temporary()
        let other = try DatabaseQueue(path: db.dbPool.path)

        let locked = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var holderError: Error?
        DispatchQueue.global().async {
            do {
                try other.write { _ in
                    locked.signal()
                    Thread.sleep(forTimeInterval: 0.3)
                }
            } catch {
                holderError = error
                locked.signal()
            }
            done.signal()
        }
        // Bounded, so a holder that fails can't hang the suite.
        #expect(locked.wait(timeout: .now() + 5) == .success)

        let start = Date()
        let session = try db.startSession(
            tool: .claude, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )
        #expect(session.conversationId == "conv-abc")
        // It waited for the other connection's lock rather than racing it.
        #expect(Date().timeIntervalSince(start) >= 0.2)
        #expect(done.wait(timeout: .now() + 5) == .success)
        #expect(holderError == nil)
    }

    @Test("Start with conversation ID")
    func startWithConversationId() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(
            tool: .claude, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )
        #expect(session.conversationId == "conv-abc")
    }

    @Test("Start ends existing active session for same pid+tool")
    func startEndsExisting() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try db.startSession(tool: .claude, directory: "/tmp/a", pid: 1234)
        let second = try db.startSession(tool: .claude, directory: "/tmp/b", pid: 1234)

        #expect(first.id != second.id)

        // First should now be completed
        let firstFetched = try db.getSession(id: first.id)
        #expect(firstFetched?.status == .completed)

        // Second should be active
        let secondFetched = try db.getSession(id: second.id)
        #expect(secondFetched?.status == .idle)
    }

    // The desktop app fires SessionStart and UserPromptSubmit together, and
    // the prompt's update usually lands first, lazily creating a bare row.
    @Test("Start adopts a row an update created for the same pid")
    func startAdoptsLazyRow() throws {
        let db = try SeshctlDatabase.temporary()
        let lazy = try db.updateSession(
            pid: 1234, tool: .claude, ask: "first prompt", status: .working,
            directory: "/tmp/repo"
        )

        let started = try db.startSession(
            tool: .claude, directory: "/tmp/repo", pid: 1234,
            conversationId: "conv-abc",
            hostAppBundleId: "com.anthropic.claudefordesktop", hostAppName: "Claude",
            windowId: "win-1", transcriptPath: "/tmp/t.jsonl",
            gitRepoName: "repo", gitBranch: "main",
            launchArgs: "claude --flag", launchDirectory: "/tmp/repo"
        )

        #expect(started.id == lazy.id)
        #expect(started.conversationId == "conv-abc")
        #expect(started.hostAppBundleId == "com.anthropic.claudefordesktop")
        #expect(started.hostAppName == "Claude")
        #expect(started.windowId == "win-1")
        #expect(started.transcriptPath == "/tmp/t.jsonl")
        #expect(started.gitRepoName == "repo")
        #expect(started.launchArgs == "claude --flag")
        #expect(started.launchDirectory == "/tmp/repo")
        // What the prompt hook recorded survives.
        #expect(started.status == .working)
        #expect(started.lastAsk == "first prompt")
        // Compare stored values: the row keeps millisecond precision.
        #expect(started.startedAt == (try db.getSession(id: lazy.id))?.startedAt)

        let rows = try db.listSessions().filter { $0.pid == 1234 }
        #expect(rows.count == 1)
    }

    // SessionStart fires again for the same conversation (e.g. after a
    // compaction) in the same process.
    @Test("Start for the same conversation keeps the row")
    func startSameConversationKeepsRow() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try db.startSession(
            tool: .claude, directory: "/tmp", pid: 1234, conversationId: "conv-abc"
        )
        try db.updateSession(pid: 1234, tool: .claude, ask: "hi", status: .working)

        let again = try db.startSession(
            tool: .claude, directory: "/tmp", pid: 1234, conversationId: "conv-abc"
        )

        #expect(again.id == first.id)
        #expect(again.lastAsk == "hi")
        #expect(again.status == .working)
    }

    @Test("Start for a different conversation in the same pid ends the old row")
    func startNewConversationEndsOld() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try db.startSession(
            tool: .claude, directory: "/tmp", pid: 1234, conversationId: "conv-a"
        )
        let second = try db.startSession(
            tool: .claude, directory: "/tmp", pid: 1234, conversationId: "conv-b"
        )

        #expect(second.id != first.id)
        #expect(try db.getSession(id: first.id)?.status == .completed)
        #expect(second.status == .idle)
    }

    // The ChatGPT app runs every Codex conversation in one process.
    @Test("Conversations in a shared process keep separate rows")
    func sharedProcessKeepsRowsApart() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try db.startSession(
            tool: .codex, directory: "/tmp/a", pid: 1234, conversationId: "conv-a",
            sharedProcess: true)
        let second = try db.startSession(
            tool: .codex, directory: "/tmp/b", pid: 1234, conversationId: "conv-b",
            sharedProcess: true)
        #expect(try db.getSession(id: first.id)?.status == .idle)

        try db.updateSession(
            pid: 1234, tool: .codex, ask: "for b", status: .working,
            conversationId: "conv-b", sharedProcess: true)
        try db.updateSession(
            pid: 1234, tool: .codex, reply: "from a", status: .idle,
            conversationId: "conv-a", sharedProcess: true)

        let a = try #require(try db.getSession(id: first.id))
        let b = try #require(try db.getSession(id: second.id))
        #expect(a.lastReply == "from a")
        #expect(a.lastAsk == nil)
        #expect(b.lastAsk == "for b")
        #expect(b.status == .working)
        #expect(try db.findActiveSession(
            pid: 1234, tool: .codex, conversationId: "conv-b", sharedProcess: true)?.id == second.id)
    }

    @Test("Update for an unknown conversation in a shared process creates a row")
    func sharedProcessUpdateCreatesRow() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try db.startSession(
            tool: .codex, directory: "/tmp", pid: 1234, conversationId: "conv-a",
            sharedProcess: true)
        let other = try db.updateSession(
            pid: 1234, tool: .codex, ask: "hi", status: .working,
            conversationId: "conv-b", launchArgs: "app-server", sharedProcess: true)

        #expect(other.id != first.id)
        #expect(other.launchArgs == "app-server")
        #expect(try db.getSession(id: first.id)?.conversationId == "conv-a")
    }

    @Test("A conversation's own row wins over one with no conversation id")
    func ownRowBeatsUnclaimedRow() throws {
        let db = try SeshctlDatabase.temporary()
        let unclaimed = try db.updateSession(pid: 1234, tool: .codex, ask: "early")
        let own = try db.startSession(
            tool: .codex, directory: "/tmp", pid: 1234, conversationId: "conv-a",
            sharedProcess: true)
        #expect(own.id == unclaimed.id)

        // Give the pid a second, unclaimed row.
        let extra = try db.startSession(
            tool: .codex, directory: "/tmp", pid: 1234, sharedProcess: true)
        #expect(extra.id != own.id)

        #expect(try db.startSession(
            tool: .codex, directory: "/tmp", pid: 1234, conversationId: "conv-a",
            sharedProcess: true).id == own.id)
        #expect(try db.findActiveSession(
            pid: 1234, tool: .codex, conversationId: "conv-a", sharedProcess: true)?.id == own.id)
    }

    @Test("Update for a new conversation in an unshared process reuses the row")
    func unsharedProcessUpdateReusesRow() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try db.startSession(
            tool: .codex, directory: "/tmp", pid: 1234, conversationId: "conv-a")
        let updated = try db.updateSession(
            pid: 1234, tool: .codex, ask: "hi", conversationId: "conv-b")

        #expect(updated.id == first.id)
        #expect(updated.conversationId == "conv-b")
    }

    @Test("Codex app-server is recognized from its launch args", arguments: [
        ("-c features.code_mode_host=true app-server --analytics-default-enabled", true),
        ("app-server --listen unix:// --managed-daemon", true),
        ("app-server", true),
        ("--model app-server app-server", true),
        ("fix the app-server bug", false),
        ("restart the app-server", false),
        ("app-server is slow", false),
        ("exec fix app-server", false),
        ("-C app-server --model x", false),
        ("resume 01a29eea", false),
    ])
    func codexAppServerLaunchArgs(args: String, expected: Bool) {
        #expect(CodexAppServer.matches(tool: .codex, launchArgs: args) == expected)
        #expect(!CodexAppServer.matches(tool: .claude, launchArgs: args))
        #expect(!CodexAppServer.matches(tool: .codex, launchArgs: nil))
    }

    @Test("Start does not end sessions for different pid")
    func startDifferentPid() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try db.startSession(tool: .claude, directory: "/tmp", pid: 1111)
        _ = try db.startSession(tool: .claude, directory: "/tmp", pid: 2222)

        let firstFetched = try db.getSession(id: first.id)
        #expect(firstFetched?.status == .idle)
    }

    @Test("Start does not end sessions for different tool")
    func startDifferentTool() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)
        _ = try db.startSession(tool: .gemini, directory: "/tmp", pid: 1234)

        let firstFetched = try db.getSession(id: first.id)
        #expect(firstFetched?.status == .idle)
    }

    @Test("Update modifies active session")
    func updateSession() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        let updated = try db.updateSession(
            pid: 1234, tool: .claude,
            ask: "hello world", status: .working
        )

        #expect(updated.lastAsk == "hello world")
        #expect(updated.status == .working)
    }

    @Test("Update truncates ask to 500 chars")
    func updateTruncatesAsk() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        let longAsk = String(repeating: "x", count: 1000)
        let updated = try db.updateSession(pid: 1234, tool: .claude, ask: longAsk)

        #expect(updated.lastAsk?.count == 500)
    }

    @Test("Update creates session if none exists (idempotent)")
    func updateCreatesSession() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.updateSession(
            pid: 9999, tool: .gemini,
            ask: "hello", status: .working
        )

        #expect(session.tool == .gemini)
        #expect(session.pid == 9999)
        #expect(session.lastAsk == "hello")
        #expect(session.status == .working)
    }

    @Test("End sets session to completed")
    func endSession() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)
        try db.endSession(pid: 1234, tool: .claude)

        let fetched = try db.getSession(id: session.id)
        #expect(fetched?.status == .completed)
    }

    @Test("End with canceled status")
    func endCanceled() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)
        try db.endSession(pid: 1234, tool: .claude, status: .canceled)

        let fetched = try db.getSession(id: session.id)
        #expect(fetched?.status == .canceled)
    }

    @Test("End on already-ended session is a no-op")
    func endAlreadyEnded() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)
        try db.endSession(pid: 1234, tool: .claude)
        // Should not throw
        try db.endSession(pid: 1234, tool: .claude)
    }

    @Test("List returns sessions ordered by updated_at DESC")
    func listOrder() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp/a", pid: 1111)
        try db.startSession(tool: .gemini, directory: "/tmp/b", pid: 2222)
        try db.startSession(tool: .codex, directory: "/tmp/c", pid: 3333)

        let sessions = try db.listSessions()
        #expect(sessions.count == 3)
        // Most recent first
        #expect(sessions[0].tool == .codex)
    }

    @Test("List filters by status")
    func listFilterStatus() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1111)
        try db.startSession(tool: .gemini, directory: "/tmp", pid: 2222)
        try db.endSession(pid: 2222, tool: .gemini)

        let idle = try db.listSessions(status: .idle)
        #expect(idle.count == 1)
        #expect(idle[0].tool == .claude)

        let completed = try db.listSessions(status: .completed)
        #expect(completed.count == 1)
        #expect(completed[0].tool == .gemini)
    }

    @Test("List filters by tool")
    func listFilterTool() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1111)
        try db.startSession(tool: .gemini, directory: "/tmp", pid: 2222)

        let claudeOnly = try db.listSessions(tool: .claude)
        #expect(claudeOnly.count == 1)
        #expect(claudeOnly[0].tool == .claude)
    }

    @Test("List respects limit")
    func listLimit() throws {
        let db = try SeshctlDatabase.temporary()
        for i in 1...5 {
            try db.startSession(tool: .claude, directory: "/tmp", pid: i)
        }

        let sessions = try db.listSessions(limit: 3)
        #expect(sessions.count == 3)
    }

    @Test("Show returns session by ID")
    func showSession() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        let fetched = try db.getSession(id: session.id)
        #expect(fetched?.id == session.id)
        #expect(fetched?.tool == .claude)
    }

    @Test("Show returns nil for unknown ID")
    func showUnknown() throws {
        let db = try SeshctlDatabase.temporary()
        let fetched = try db.getSession(id: "nonexistent")
        #expect(fetched == nil)
    }

    @Test("Multiple sessions can share a conversation ID")
    func conversationContinuity() throws {
        let db = try SeshctlDatabase.temporary()
        let first = try db.startSession(
            tool: .claude, directory: "/tmp", pid: 1111,
            conversationId: "conv-123"
        )
        try db.endSession(pid: 1111, tool: .claude)

        let second = try db.startSession(
            tool: .claude, directory: "/tmp", pid: 2222,
            conversationId: "conv-123"
        )

        #expect(first.conversationId == second.conversationId)
        #expect(first.id != second.id)
    }

    @Test("GC deletes old completed sessions")
    func gcDeletesOld() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)
        try db.endSession(pid: 1234, tool: .claude)

        // Negative olderThan puts the cutoff in the future, so everything is "old"
        let (deleted, _) = try db.gc(olderThan: -1)
        #expect(deleted == 1)

        let sessions = try db.listSessions()
        #expect(sessions.isEmpty)
    }

    @Test("GC marks stale sessions when PID is dead")
    func gcMarksStale() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 99999)

        let (_, markedStale) = try db.gc(isProcessAlive: { _ in false })
        #expect(markedStale == 1)

        let sessions = try db.listSessions(status: .stale)
        #expect(sessions.count == 1)
    }

    @Test("GC does not mark stale if PID is alive")
    func gcDoesNotMarkAlive() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        let (_, markedStale) = try db.gc(isProcessAlive: { _ in true })
        #expect(markedStale == 0)

        let sessions = try db.listSessions(status: .idle)
        #expect(sessions.count == 1)
    }

    @Test("Status transitions: idle → working → idle")
    func statusTransitions() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        var session = try db.updateSession(pid: 1234, tool: .claude, status: .working)
        #expect(session.status == .working)

        session = try db.updateSession(pid: 1234, tool: .claude, status: .idle)
        #expect(session.status == .idle)
    }

    @Test("Status transitions: working → waiting → working")
    func waitingStatusTransitions() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        var session = try db.updateSession(pid: 1234, tool: .claude, status: .working)
        #expect(session.status == .working)

        session = try db.updateSession(pid: 1234, tool: .claude, status: .waiting)
        #expect(session.status == .waiting)

        session = try db.updateSession(pid: 1234, tool: .claude, status: .working)
        #expect(session.status == .working)
    }

    @Test("Waiting counts as active")
    func waitingIsActive() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)
        try db.updateSession(pid: 1234, tool: .claude, status: .working)
        let session = try db.updateSession(pid: 1234, tool: .claude, status: .waiting)

        #expect(session.isActive)
    }

    @Test("Waiting sessions appear in active session lookup")
    func waitingInActiveSessionLookup() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)
        try db.updateSession(pid: 1234, tool: .claude, status: .working)
        try db.updateSession(pid: 1234, tool: .claude, status: .waiting)

        let found = try db.findActiveSession(pid: 1234, tool: .claude)
        #expect(found != nil)
        #expect(found?.status == .waiting)
    }

    @Test("Late Notification ignored when session is idle (Stop fired first)")
    func waitingIgnoredWhenIdle() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        // Simulate: working → idle (Stop) → waiting (stale Notification)
        try db.updateSession(pid: 1234, tool: .claude, status: .working)
        try db.updateSession(pid: 1234, tool: .claude, status: .idle)
        let session = try db.updateSession(pid: 1234, tool: .claude, status: .waiting)

        // Should remain idle — late Notification is stale
        #expect(session.status == .idle)
    }

    @Test("PreToolUse resumes working from waiting (ask answered)")
    func preToolUseResumesFromWaiting() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        // Simulate: working → waiting (Notification) → working (PreToolUse)
        try db.updateSession(pid: 1234, tool: .claude, status: .working)
        try db.updateSession(pid: 1234, tool: .claude, status: .waiting)
        let session = try db.updateSession(pid: 1234, tool: .claude, status: .working)

        #expect(session.status == .working)
    }

    @Test("Full ask cycle: working → waiting → working → idle")
    func fullAskCycle() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        // UserPromptSubmit → working
        var session = try db.updateSession(pid: 1234, tool: .claude, status: .working)
        #expect(session.status == .working)

        // Notification → waiting (Claude asks user)
        session = try db.updateSession(pid: 1234, tool: .claude, status: .waiting)
        #expect(session.status == .waiting)

        // PreToolUse → working (user answered, Claude resumes)
        session = try db.updateSession(pid: 1234, tool: .claude, status: .working)
        #expect(session.status == .working)

        // Stop → idle
        session = try db.updateSession(pid: 1234, tool: .claude, status: .idle)
        #expect(session.status == .idle)
    }

    @Test("Skip-git update preserves existing git fields")
    func skipGitPreservesFields() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        // Set git fields via normal update
        try db.updateSession(pid: 1234, tool: .claude, gitRepoName: "myrepo", gitBranch: "main")

        // Status-only update with nil git fields (simulates --skip-git)
        let session = try db.updateSession(pid: 1234, tool: .claude, status: .working)

        #expect(session.gitRepoName == "myrepo")
        #expect(session.gitBranch == "main")
    }

    @Test("Waiting transition ignored from completed session")
    func waitingIgnoredWhenCompleted() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)
        try db.endSession(pid: 1234, tool: .claude)

        // Verify the session is completed
        let fetched = try db.getSession(id: session.id)
        #expect(fetched?.status == .completed)

        // A late Notification creates a new session (no active one to update)
        let created = try db.updateSession(pid: 1234, tool: .claude, status: .waiting)
        #expect(created.id != session.id)
        #expect(created.status == .waiting)

        // Original session unchanged
        let original = try db.getSession(id: session.id)
        #expect(original?.status == .completed)
    }

    @Test("findActiveSession returns the right session")
    func findActiveSession() throws {
        let db = try SeshctlDatabase.temporary()
        let created = try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        let found = try db.findActiveSession(pid: 1234, tool: .claude)
        #expect(found?.id == created.id)

        let notFound = try db.findActiveSession(pid: 1234, tool: .gemini)
        #expect(notFound == nil)
    }

    // MARK: - Unread (markSessionRead) Tests

    @Test("New sessions start as read")
    func newSessionStartsAsRead() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)
        #expect(session.lastReadAt != nil)
        #expect(session.lastReadAt == session.updatedAt)
    }

    @Test("markSessionRead sets last_read_at")
    func markSessionRead() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        try db.markSessionRead(id: session.id)

        let fetched = try db.getSession(id: session.id)
        #expect(fetched?.lastReadAt != nil)
    }

    // MARK: - Git Context Tests

    @Test("Start stores git context")
    func startStoresGitContext() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(
            tool: .claude, directory: "/tmp/test", pid: 1234,
            gitRepoName: "seshctl", gitBranch: "main"
        )

        #expect(session.gitRepoName == "seshctl")
        #expect(session.gitBranch == "main")

        let fetched = try db.getSession(id: session.id)
        #expect(fetched?.gitRepoName == "seshctl")
        #expect(fetched?.gitBranch == "main")
    }

    @Test("Update stores git context")
    func updateStoresGitContext() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        let updated = try db.updateSession(
            pid: 1234, tool: .claude,
            gitRepoName: "seshctl", gitBranch: "feat-auth"
        )

        #expect(updated.gitRepoName == "seshctl")
        #expect(updated.gitBranch == "feat-auth")

        let fetched = try db.getSession(id: updated.id)
        #expect(fetched?.gitRepoName == "seshctl")
        #expect(fetched?.gitBranch == "feat-auth")
    }

    @Test("Start with nil git context")
    func startWithNilGitContext() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(tool: .claude, directory: "/tmp", pid: 1234)

        #expect(session.gitRepoName == nil)
        #expect(session.gitBranch == nil)
    }

    // MARK: - Launch Args Tests

    @Test("startSession stores launch args")
    func startSessionStoresLaunchArgs() throws {
        let db = try SeshctlDatabase.temporary()
        _ = try db.startSession(
            tool: .claude, directory: "/tmp/test", pid: 1234,
            launchArgs: "--dangerously-skip-permissions"
        )

        // Re-fetch to verify it was persisted
        let fetched = try db.findActiveSession(pid: 1234, tool: .claude)
        #expect(fetched?.launchArgs == "--dangerously-skip-permissions")
    }

    @Test("startSession with nil launch args")
    func startSessionNilLaunchArgs() throws {
        let db = try SeshctlDatabase.temporary()
        _ = try db.startSession(
            tool: .claude, directory: "/tmp/test", pid: 1234
        )

        let fetched = try db.findActiveSession(pid: 1234, tool: .claude)
        #expect(fetched?.launchArgs == nil)
    }

    @Test("startSession with empty launch args stores nil")
    func startSessionEmptyLaunchArgs() throws {
        let db = try SeshctlDatabase.temporary()
        _ = try db.startSession(
            tool: .claude, directory: "/tmp/test", pid: 1234,
            launchArgs: ""
        )

        // Empty string should be stored as empty string (not nil)
        let fetched = try db.findActiveSession(pid: 1234, tool: .claude)
        #expect(fetched?.launchArgs == "")
    }

    // MARK: - Launch Directory Tests

    @Test("startSession defaults launchDirectory to directory")
    func startSessionSetsLaunchDirectoryToDirectoryByDefault() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(
            tool: .claude, directory: "/tmp/launch", pid: 1234
        )

        #expect(session.launchDirectory == "/tmp/launch")

        let fetched = try db.findActiveSession(pid: 1234, tool: .claude)
        #expect(fetched?.launchDirectory == "/tmp/launch")
    }

    @Test("startSession stores explicit launchDirectory")
    func startSessionExplicitLaunchDirectory() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(
            tool: .claude, directory: "/tmp/dir", pid: 1234,
            launchDirectory: "/tmp/launch"
        )

        #expect(session.launchDirectory == "/tmp/launch")
        #expect(session.directory == "/tmp/dir")

        let fetched = try db.findActiveSession(pid: 1234, tool: .claude)
        #expect(fetched?.launchDirectory == "/tmp/launch")
        #expect(fetched?.directory == "/tmp/dir")
    }

    @Test("updateSession does not change launchDirectory")
    func updateSessionDoesNotChangeLaunchDirectory() throws {
        let db = try SeshctlDatabase.temporary()
        _ = try db.startSession(
            tool: .claude, directory: "/tmp/launch", pid: 1234
        )

        _ = try db.updateSession(
            pid: 1234, tool: .claude, directory: "/tmp/worktree"
        )

        let fetched = try db.findActiveSession(pid: 1234, tool: .claude)
        #expect(fetched?.directory == "/tmp/worktree")
        #expect(fetched?.launchDirectory == "/tmp/launch")
    }

    // MARK: - Host Workspace Folder Tests

    @Test("startSession stores explicit hostWorkspaceFolder")
    func startSessionStoresHostWorkspaceFolder() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(
            tool: .claude, directory: "/tmp/dir", pid: 1234,
            hostWorkspaceFolder: "/tmp/workspace"
        )

        #expect(session.hostWorkspaceFolder == "/tmp/workspace")

        let fetched = try db.findActiveSession(pid: 1234, tool: .claude)
        #expect(fetched?.hostWorkspaceFolder == "/tmp/workspace")
    }

    @Test("startSession defaults hostWorkspaceFolder to nil")
    func startSessionDefaultsHostWorkspaceFolderToNil() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(
            tool: .claude, directory: "/tmp/dir", pid: 1234
        )

        #expect(session.hostWorkspaceFolder == nil)

        let fetched = try db.findActiveSession(pid: 1234, tool: .claude)
        #expect(fetched?.hostWorkspaceFolder == nil)
    }

    // MARK: - Conversation-ID Matching Tests
    //
    // Required for tools (e.g. Cursor 1.7+) whose hook subprocess PIDs are
    // not stable across events. Matching is done on conversation_id+tool.

    @Test("findActiveSession(conversationId:tool:) returns the right session")
    func findActiveSessionByConversationId() throws {
        let db = try SeshctlDatabase.temporary()
        let created = try db.startSession(
            tool: .cursor, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )

        let found = try db.findActiveSession(conversationId: "conv-abc", tool: .cursor)
        #expect(found?.id == created.id)
    }

    @Test("findActiveSession(conversationId:tool:) returns nil when no match")
    func findActiveSessionByConversationIdNoMatch() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(
            tool: .cursor, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )

        let notFound = try db.findActiveSession(conversationId: "conv-xyz", tool: .cursor)
        #expect(notFound == nil)
    }

    @Test("findActiveSession(conversationId:tool:) requires tool match")
    func findActiveSessionByConversationIdRequiresTool() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(
            tool: .cursor, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )

        // Same conversationId but wrong tool — no match
        let notFound = try db.findActiveSession(conversationId: "conv-abc", tool: .claude)
        #expect(notFound == nil)
    }

    @Test("findActiveSession(conversationId:tool:) skips completed sessions")
    func findActiveSessionByConversationIdSkipsCompleted() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(
            tool: .cursor, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )
        try db.endSession(conversationId: "conv-abc", tool: .cursor)

        let notFound = try db.findActiveSession(conversationId: "conv-abc", tool: .cursor)
        #expect(notFound == nil)
    }

    @Test("updateSession(conversationId:tool:) updates matched row")
    func updateSessionByConversationId() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(
            tool: .cursor, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )

        let updated = try db.updateSession(
            conversationId: "conv-abc", tool: .cursor,
            ask: "hello world",
            status: .working,
            transcriptPath: "/tmp/transcript.jsonl",
            directory: "/tmp/work"
        )

        #expect(updated.conversationId == "conv-abc")
        #expect(updated.lastAsk == "hello world")
        #expect(updated.status == .working)
        #expect(updated.transcriptPath == "/tmp/transcript.jsonl")
        #expect(updated.directory == "/tmp/work")
    }

    @Test("updateSession(conversationId:tool:) truncates ask to 500 chars")
    func updateSessionByConversationIdTruncates() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(
            tool: .cursor, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )

        let longAsk = String(repeating: "x", count: 1000)
        let updated = try db.updateSession(
            conversationId: "conv-abc", tool: .cursor, ask: longAsk
        )

        #expect(updated.lastAsk?.count == 500)
    }

    @Test("updateSession(conversationId:tool:) lazy-creates with nil pid when no match")
    func updateSessionByConversationIdLazyCreate() throws {
        let db = try SeshctlDatabase.temporary()

        let created = try db.updateSession(
            conversationId: "conv-new", tool: .cursor,
            ask: "first prompt",
            status: .working
        )

        #expect(created.tool == .cursor)
        #expect(created.conversationId == "conv-new")
        #expect(created.pid == nil)
        #expect(created.lastAsk == "first prompt")
        #expect(created.status == .working)

        // The lazy-created row is findable via the conversation-id lookup.
        let found = try db.findActiveSession(conversationId: "conv-new", tool: .cursor)
        #expect(found?.id == created.id)
    }

    @Test("updateSession(conversationId:tool:) lazy-create writes host-app fields")
    func updateSessionByConversationIdLazyCreateWritesHostApp() throws {
        let db = try SeshctlDatabase.temporary()

        // Simulates the missed-sessionStart path: the first event seen for a
        // conversation is beforeSubmitPrompt; the hook passes --host-app-*
        // so the new row is focusable.
        let created = try db.updateSession(
            conversationId: "conv-late", tool: .cursor,
            ask: "first prompt",
            status: .working,
            directory: "/tmp/proj",
            hostAppBundleId: "com.todesktop.230313mzl4w4u92",
            hostAppName: "Cursor"
        )

        #expect(created.hostAppBundleId == "com.todesktop.230313mzl4w4u92")
        #expect(created.hostAppName == "Cursor")
        #expect(created.directory == "/tmp/proj")
    }

    @Test("updateSession(conversationId:tool:) fills nil host-app fields on later event")
    func updateSessionByConversationIdFillsNilHostApp() throws {
        let db = try SeshctlDatabase.temporary()

        // First event arrived without host-app info (e.g. an old hook script
        // that didn't pass them).
        let first = try db.updateSession(
            conversationId: "conv-late", tool: .cursor,
            ask: "first prompt"
        )
        #expect(first.hostAppBundleId == nil)
        #expect(first.hostAppName == nil)

        // Second event supplies them — should fill in the nils.
        let second = try db.updateSession(
            conversationId: "conv-late", tool: .cursor,
            reply: "answer",
            hostAppBundleId: "com.todesktop.230313mzl4w4u92",
            hostAppName: "Cursor"
        )
        #expect(second.id == first.id)
        #expect(second.hostAppBundleId == "com.todesktop.230313mzl4w4u92")
        #expect(second.hostAppName == "Cursor")
    }

    @Test("updateSession(conversationId:tool:) does not overwrite non-nil host-app fields")
    func updateSessionByConversationIdPreservesHostApp() throws {
        let db = try SeshctlDatabase.temporary()

        // Row was started with concrete host-app info (e.g., sessionStart fired).
        let started = try db.startSession(
            tool: .cursor, directory: "/tmp", pid: 4242,
            conversationId: "conv-abc",
            hostAppBundleId: "com.todesktop.230313mzl4w4u92",
            hostAppName: "Cursor"
        )
        #expect(started.hostAppBundleId == "com.todesktop.230313mzl4w4u92")

        // A later update tries to set DIFFERENT host-app values — the row
        // must keep the original (first-writer-wins).
        let updated = try db.updateSession(
            conversationId: "conv-abc", tool: .cursor,
            ask: "hi",
            hostAppBundleId: "com.something.else",
            hostAppName: "SomeOtherApp"
        )
        #expect(updated.hostAppBundleId == "com.todesktop.230313mzl4w4u92")
        #expect(updated.hostAppName == "Cursor")
    }

    @Test("updateSession(conversationId:tool:) waiting from idle is ignored")
    func updateSessionByConversationIdWaitingFromIdleIgnored() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(
            tool: .cursor, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )

        // Late Notification: tries to set waiting when status is idle
        let session = try db.updateSession(
            conversationId: "conv-abc", tool: .cursor, status: .waiting
        )

        // Should remain idle — late Notification is stale
        #expect(session.status == .idle)
    }

    @Test("endSession(id:) ends the matching active row")
    func endSessionById() throws {
        let db = try SeshctlDatabase.temporary()
        let target = try db.startSession(tool: .codex, directory: "/tmp", pid: 1234)
        let other = try db.startSession(tool: .codex, directory: "/tmp", pid: 5678)

        try db.endSession(id: target.id, status: .stale)

        #expect(try db.getSession(id: target.id)?.status == .stale)
        #expect(try db.getSession(id: other.id)?.status == .idle)
    }

    @Test("endSession(id:) leaves an already-ended row alone")
    func endSessionByIdAlreadyEnded() throws {
        let db = try SeshctlDatabase.temporary()
        let session = try db.startSession(tool: .codex, directory: "/tmp", pid: 1234)
        try db.endSession(pid: 1234, tool: .codex)

        try db.endSession(id: session.id, status: .stale)

        #expect(try db.getSession(id: session.id)?.status == .completed)
    }

    @Test("endSession(conversationId:tool:) sets status to completed by default")
    func endSessionByConversationId() throws {
        let db = try SeshctlDatabase.temporary()
        let created = try db.startSession(
            tool: .cursor, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )

        try db.endSession(conversationId: "conv-abc", tool: .cursor)

        let fetched = try db.getSession(id: created.id)
        #expect(fetched?.status == .completed)
    }

    @Test("endSession(conversationId:tool:) accepts custom status")
    func endSessionByConversationIdCustomStatus() throws {
        let db = try SeshctlDatabase.temporary()
        let created = try db.startSession(
            tool: .cursor, directory: "/tmp", pid: 1234,
            conversationId: "conv-abc"
        )

        try db.endSession(conversationId: "conv-abc", tool: .cursor, status: .canceled)

        let fetched = try db.getSession(id: created.id)
        #expect(fetched?.status == .canceled)
    }

    @Test("endSession(conversationId:tool:) is a no-op when no match")
    func endSessionByConversationIdNoMatch() throws {
        let db = try SeshctlDatabase.temporary()

        // No matching active session — should not throw, should not insert.
        try db.endSession(conversationId: "conv-nonexistent", tool: .cursor)

        let sessions = try db.listSessions()
        #expect(sessions.isEmpty)
    }

    @Test("startSession(conversationId:tool:) creates a new row with nil pid")
    func startSessionByConversationId() throws {
        let db = try SeshctlDatabase.temporary()

        let session = try db.startSession(
            conversationId: "conv-abc",
            tool: .cursor,
            directory: "/tmp/cursor",
            hostAppBundleId: "com.todesktop.230313mzl4w4u92",
            hostAppName: "Cursor",
            transcriptPath: "/tmp/transcript.jsonl"
        )

        #expect(session.conversationId == "conv-abc")
        #expect(session.tool == .cursor)
        #expect(session.directory == "/tmp/cursor")
        #expect(session.pid == nil)
        #expect(session.hostAppBundleId == "com.todesktop.230313mzl4w4u92")
        #expect(session.hostAppName == "Cursor")
        #expect(session.transcriptPath == "/tmp/transcript.jsonl")
        #expect(session.status == .idle)
        // Persisted and findable by conversationId.
        let found = try db.findActiveSession(conversationId: "conv-abc", tool: .cursor)
        #expect(found?.id == session.id)
    }

    @Test("startSession(conversationId:tool:) ends existing active row for same conversationId+tool")
    func startSessionByConversationIdEndsExisting() throws {
        let db = try SeshctlDatabase.temporary()

        let first = try db.startSession(
            conversationId: "conv-abc",
            tool: .cursor,
            directory: "/tmp/cursor"
        )

        // A second start for the SAME conversationId+tool should end the
        // first and insert a new active row (mirrors the pid-keyed
        // end-then-insert pattern).
        let second = try db.startSession(
            conversationId: "conv-abc",
            tool: .cursor,
            directory: "/tmp/cursor"
        )

        let firstFetched = try db.getSession(id: first.id)
        #expect(firstFetched?.status == .completed)
        #expect(second.id != first.id)
        #expect(second.status == .idle)
        let found = try db.findActiveSession(conversationId: "conv-abc", tool: .cursor)
        #expect(found?.id == second.id)
    }

    @Test("startSession(conversationId:tool:) does not collapse distinct conversations regardless of PID collision")
    func startSessionByConversationIdRegression() throws {
        // Regression test for the Cursor PPID-coincidence bug: two
        // sessionStart hook invocations for DIFFERENT conversations whose
        // /bin/zsh -c subprocess happens to receive the same PPID must
        // produce two independent active rows, not one row that overwrites
        // the other. Conversation-id keying achieves that — and because the
        // conversationId-keyed startSession path stores pid: nil, there is
        // no pid to collide on at all.
        let db = try SeshctlDatabase.temporary()

        let first = try db.startSession(
            conversationId: "conv-A",
            tool: .cursor,
            directory: "/tmp/a"
        )

        let second = try db.startSession(
            conversationId: "conv-B",
            tool: .cursor,
            directory: "/tmp/b"
        )

        // Both rows are active and distinct.
        #expect(first.id != second.id)
        #expect(first.pid == nil)
        #expect(second.pid == nil)

        let firstFetched = try db.getSession(id: first.id)
        let secondFetched = try db.getSession(id: second.id)
        #expect(firstFetched?.status == .idle)
        #expect(secondFetched?.status == .idle)

        // Each is independently findable by its conversationId.
        let foundA = try db.findActiveSession(conversationId: "conv-A", tool: .cursor)
        let foundB = try db.findActiveSession(conversationId: "conv-B", tool: .cursor)
        #expect(foundA?.id == first.id)
        #expect(foundB?.id == second.id)
    }

    @Test("conversation-id and pid keying are isolated across tools")
    func conversationIdAndPidKeyingIsolated() throws {
        let db = try SeshctlDatabase.temporary()

        // Cursor row keyed by conversation_id (pid happens to be 1234)
        let cursorSession = try db.startSession(
            tool: .cursor, directory: "/tmp/cursor", pid: 1234,
            conversationId: "shared-id"
        )

        // Claude row keyed by pid with the SAME conversation_id string
        // (deliberately set to verify AND-filtering of conversation_id + tool)
        let claudeSession = try db.startSession(
            tool: .claude, directory: "/tmp/claude", pid: 5678,
            conversationId: "shared-id"
        )

        // Updating cursor by conversation_id hits cursor's row only.
        let updated = try db.updateSession(
            conversationId: "shared-id", tool: .cursor, ask: "for cursor"
        )
        #expect(updated.id == cursorSession.id)

        // Claude's row is unchanged.
        let claudeFetched = try db.getSession(id: claudeSession.id)
        #expect(claudeFetched?.lastAsk == nil)

        // Updating claude by conversation_id hits claude's row only.
        let claudeUpdated = try db.updateSession(
            conversationId: "shared-id", tool: .claude, ask: "for claude"
        )
        #expect(claudeUpdated.id == claudeSession.id)

        // Cursor's row's lastAsk is untouched by the claude update.
        let cursorFetched = try db.getSession(id: cursorSession.id)
        #expect(cursorFetched?.lastAsk == "for cursor")
    }

    // MARK: - listRecentSessions (from #72)

    @Test("Recents lists closed sessions only")
    func recentsExcludesActive() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp/live", pid: 111)
        try db.startSession(tool: .claude, directory: "/tmp/dead", pid: 222)
        try db.endSession(pid: 222, tool: .claude)

        let recents = try db.listRecentSessions()

        #expect(recents.count == 1)
        #expect(recents[0].directory == "/tmp/dead")
    }

    @Test("Recents keeps the newest row per conversation")
    func recentsDedupesByConversation() throws {
        let db = try SeshctlDatabase.temporary()
        // Write the twins directly. `startSession` now collapses them, so this
        // reproduces rows left on disk by a build from before that landed.
        for (index, directory) in ["/tmp/old", "/tmp/mid", "/tmp/new"].enumerated() {
            let session = Session(
                id: "row-\(index)",
                conversationId: "conv-1",
                tool: .claude,
                directory: directory,
                launchDirectory: directory,
                hostWorkspaceFolder: nil,
                lastAsk: nil,
                lastReply: nil,
                status: .completed,
                pid: nil,
                hostAppBundleId: nil,
                hostAppName: nil,
                windowId: nil,
                transcriptPath: nil,
                gitRepoName: nil,
                gitBranch: nil,
                launchArgs: nil,
                startedAt: Date(timeIntervalSince1970: 1000),
                updatedAt: Date(timeIntervalSince1970: 1000 + Double(index)),
                lastReadAt: nil
            )
            try db.dbPool.write { try session.insert($0) }
        }

        let recents = try db.listRecentSessions()

        #expect(recents.count == 1)
        #expect(recents[0].directory == "/tmp/new")
    }

    @Test("Recents keeps every row that has no conversation id")
    func recentsKeepsNullConversationRows() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp/a", pid: 111)
        try db.endSession(pid: 111, tool: .claude)
        try db.startSession(tool: .claude, directory: "/tmp/b", pid: 222)
        try db.endSession(pid: 222, tool: .claude)

        #expect(try db.listRecentSessions().count == 2)
    }

    @Test("Recents separates the same conversation id across tools")
    func recentsDedupePerTool() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(
            tool: .claude, directory: "/tmp/a", pid: 111, conversationId: "shared")
        try db.endSession(pid: 111, tool: .claude)
        try db.startSession(
            tool: .codex, directory: "/tmp/b", pid: 222, conversationId: "shared")
        try db.endSession(pid: 222, tool: .codex)

        #expect(try db.listRecentSessions().count == 2)
    }

    @Test("Recents honours its limit")
    func recentsRespectsLimit() throws {
        let db = try SeshctlDatabase.temporary()
        for pid in 1...5 {
            try db.startSession(tool: .claude, directory: "/tmp/\(pid)", pid: pid)
            try db.endSession(pid: pid, tool: .claude)
        }

        #expect(try db.listRecentSessions(limit: 3).count == 3)
    }

    @Test("Recents is ordered newest first")
    func recentsOrderedNewestFirst() throws {
        let db = try SeshctlDatabase.temporary()
        for pid in 1...3 {
            try db.startSession(tool: .claude, directory: "/tmp/\(pid)", pid: pid)
            try db.endSession(pid: pid, tool: .claude)
        }

        let recents = try db.listRecentSessions()
        let stamps = recents.map(\.updatedAt)
        #expect(stamps == stamps.sorted(by: >))
    }

    @Test("Recents hides a closed row whose conversation is running again")
    func recentsHidesLiveConversations() throws {
        let db = try SeshctlDatabase.temporary()
        // A closed run, then the same conversation resumed under a new pid.
        // Write the closed row directly so `collapseInactiveTwins` doesn't
        // remove it first; the point is the query-layer guard.
        let closed = Session(
            id: "closed-row",
            conversationId: "conv-1",
            tool: .claude,
            directory: "/tmp/a",
            launchDirectory: "/tmp/a",
            hostWorkspaceFolder: nil,
            lastAsk: nil,
            lastReply: nil,
            status: .stale,
            pid: 111,
            hostAppBundleId: nil,
            hostAppName: nil,
            windowId: nil,
            transcriptPath: nil,
            gitRepoName: nil,
            gitBranch: nil,
            launchArgs: nil,
            startedAt: Date(timeIntervalSince1970: 1000),
            updatedAt: Date(timeIntervalSince1970: 1000),
            lastReadAt: nil
        )
        try db.dbPool.write { try closed.insert($0) }
        try db.startSession(
            tool: .claude, directory: "/tmp/a", pid: 222, conversationId: "conv-1")

        #expect(try db.listRecentSessions().isEmpty)
    }

    @Test("A closed row stays in recents while a different conversation is live")
    func recentsKeepsUnrelatedClosedRows() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(
            tool: .claude, directory: "/tmp/a", pid: 111, conversationId: "conv-1")
        try db.endSession(pid: 111, tool: .claude)
        try db.startSession(
            tool: .claude, directory: "/tmp/b", pid: 222, conversationId: "conv-2")

        let recents = try db.listRecentSessions()

        #expect(recents.count == 1)
        #expect(recents[0].conversationId == "conv-1")
    }

    @Test("reopenableOnly drops rows with no conversation id before the limit")
    func recentsReopenableOnlyFiltersBeforeLimit() throws {
        let db = try SeshctlDatabase.temporary()
        try db.startSession(tool: .claude, directory: "/tmp/resumable", pid: 1, conversationId: "conv-1")
        try db.endSession(pid: 1, tool: .claude)
        // Newer rows with nothing to resume, enough to fill a limit of 2.
        for pid in 2...3 {
            try db.startSession(tool: .claude, directory: "/tmp/anon-\(pid)", pid: pid)
            try db.endSession(pid: pid, tool: .claude)
        }
        try db.dbPool.write {
            try $0.execute(sql: "UPDATE sessions SET updated_at = ? WHERE conversation_id = 'conv-1'",
                           arguments: [Date(timeIntervalSince1970: 1)])
        }

        let recents = try db.listRecentSessions(limit: 2, reopenableOnly: true)

        #expect(recents.map(\.conversationId) == ["conv-1"])
        #expect(try db.listRecentSessions(limit: 2).count == 2, "the default still keeps them")
    }

    @Test("A conversation title is stored per conversation and tool, and replaced on re-pick")
    func conversationTitlesUpsert() throws {
        let db = try SeshctlDatabase.temporary()
        try db.setConversationTitle(conversationId: "c1", tool: .claude, title: "First")
        try db.setConversationTitle(conversationId: "c1", tool: .codex, title: "Codex one")
        try db.setConversationTitle(conversationId: "c1", tool: .claude, title: "Second")

        let titles = try db.conversationTitles()

        #expect(titles == [
            ConversationTitleKey(conversationId: "c1", tool: .claude): "Second",
            ConversationTitleKey(conversationId: "c1", tool: .codex): "Codex one",
        ])
    }

    /// Upgrading from a pre-v18 database: v18 must clear only the Claude
    /// cursor (so the next text pass backfills titles), and v19 must index
    /// every title stored before `title_fts` existed.
    @Test("Migrating from v17 backfills title_fts and clears only the Claude cursor")
    func migrationFromV17BackfillsTitleIndex() throws {
        let queue = try DatabaseQueue()
        let migrator = SeshctlDatabase.makeMigrator()

        try migrator.migrate(queue, upTo: "v17_truncate_oversized_recall_text")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO conversation_titles (conversation_id, tool, title, updated_at) VALUES
                    ('conv-a', 'claude', 'Picked alpha', 1),
                    ('conv-b', 'codex', 'Picked beta', 2);
                INSERT INTO recall_cursors (adapter_name, cursor_json, updated_at) VALUES
                    ('claude', '{}', 1),
                    ('codex', '{"offset":42}', 1);
                INSERT INTO recall_entries (agent, role, session_id, project, timestamp, text, text_hash) VALUES
                    ('claude', 'user', 's1', '/p', 1, 'hello there', 'h1');
                """)
        }

        try migrator.migrate(queue, upTo: "v18_create_recall_titles")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO recall_titles (agent, session_id, ai_title, custom_title) VALUES
                    ('claude', 's1', 'AI one', 'Custom one'),
                    ('claude', 's2', 'AI two', NULL),
                    ('claude', 's3', NULL, 'Custom three'),
                    ('claude', 's4', NULL, NULL);
                """)
        }

        try migrator.migrate(queue)

        struct TitleRow: Hashable {
            let title: String
            let agent: String
            let sessionId: String
            let source: String
        }
        let fetched = try queue.read { db in
            try GRDB.Row.fetchAll(
                db, sql: "SELECT title, agent, session_id, source FROM title_fts"
            ).map { r in
                TitleRow(title: r["title"], agent: r["agent"], sessionId: r["session_id"], source: r["source"])
            }
        }
        let cursors = try queue.read { db in
            try String.fetchAll(
                db, sql: "SELECT adapter_name FROM recall_cursors ORDER BY adapter_name")
        }

        #expect(fetched.count == 6)
        #expect(Set(fetched) == [
            TitleRow(title: "AI one", agent: "claude", sessionId: "s1", source: "ai"),
            TitleRow(title: "Custom one", agent: "claude", sessionId: "s1", source: "custom"),
            TitleRow(title: "AI two", agent: "claude", sessionId: "s2", source: "ai"),
            TitleRow(title: "Custom three", agent: "claude", sessionId: "s3", source: "custom"),
            TitleRow(title: "Picked alpha", agent: "claude", sessionId: "conv-a", source: "picked"),
            TitleRow(title: "Picked beta", agent: "codex", sessionId: "conv-b", source: "picked"),
        ])
        #expect(cursors == ["codex"])
        let codexCursor = try queue.read { db in
            try String.fetchOne(
                db, sql: "SELECT cursor_json FROM recall_cursors WHERE adapter_name = 'codex'")
        }
        #expect(codexCursor == #"{"offset":42}"#)
        let entryCount = try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM recall_entries")
        }
        #expect(entryCount == 1, "upgrading keeps the indexed messages")
    }
}
