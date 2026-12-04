import Foundation
import SwiftUI
import SeshctlCore
import SeshctlRecall
import os

private let detailLogger = Logger(subsystem: "app.seshctl", category: "detail")

@MainActor
public final class SessionDetailViewModel: ObservableObject {
    public let session: Session?
    public let recallResult: RecallResult?
    private let projectsRoot: URL

    @Published public internal(set) var turns: [ConversationTurn] = [] {
        didSet { displayItems = TranscriptDisplay.build(turns) }
    }
    @Published public internal(set) var displayItems: [DisplayItem] = []
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var error: String?
    /// The matched message from the history index, shown under `error` when
    /// a history result's transcript is deleted and the index has nothing
    /// else for the session.
    @Published public private(set) var indexedMessage: String?
    /// True when `turns` were rebuilt from the history index because the
    /// transcript file is gone. The view shows a banner saying so.
    @Published public private(set) var isRebuiltFromHistory: Bool = false
    /// Turn to scroll to when the transcript first appears, instead of the
    /// bottom: the matched message of a rebuilt history session.
    @Published public private(set) var initialScrollTurnId: String?

    /// Loads a session's indexed messages by agent and session id. Tests
    /// swap it to avoid the shared recall stack.
    var historyProvider: @Sendable (String, String) async throws -> [ConversationTurn] = { agent, sessionID in
        try await RecallService.sessionHistory(agent: agent, sessionID: sessionID)
    }
    @Published public var scrollCommand: ScrollCommand?
    @Published public var scrollToTurnId: String?
    public var scrollAnchor: UnitPoint = .center
    @Published public var isSearching: Bool = false
    @Published public var searchQuery: String = ""
    @Published public private(set) var searchMatches: [SearchMatch] = []
    @Published public private(set) var currentMatchIndex: Int = -1

    public struct SearchMatch: Equatable {
        public let turnIndex: Int
        public let turnId: String
        public let range: Range<String.Index>
    }

    public enum ScrollCommand: Equatable {
        case lineDown
        case lineUp
        case halfPageDown
        case halfPageUp
        case pageDown
        case pageUp
        case top
        case bottom
    }

    /// Display name for the header (repo name or directory basename).
    public var displayName: String {
        if let session {
            return session.gitRepoName ?? (session.directory as NSString).lastPathComponent
        }
        if let recallResult {
            // Last path component of project (e.g., "/Users/julian/Documents/me/seshctl" -> "seshctl")
            return (recallResult.project as NSString).lastPathComponent
        }
        return "Unknown"
    }

    /// Tool name for the header.
    public var toolName: String {
        if let session { return session.tool.rawValue }
        if let recallResult { return recallResult.agent }
        return ""
    }

    /// Git branch for the header (only available from Session).
    public var gitBranch: String? {
        session?.gitBranch
    }

    /// Git repo name for this session, if any. No production caller after
    /// the detail-header repo-accent change — kept as a passthrough so
    /// `SessionDetailViewModelTests` can assert on it and so future header
    /// surfaces (tooltips, analytics) can wire in without re-deriving it
    /// from `session?.gitRepoName`.
    public var gitRepoName: String? {
        session?.gitRepoName
    }

    /// True when there is an active search query string. The existing
    /// `isSearching` flag is true while the search bar is open; this is true
    /// only when there's actual query text that should drive highlighting.
    public var isSearchActive: Bool { !searchQuery.isEmpty }

    /// Secondary directory label (when repo name differs from dir name).
    public var directoryLabel: String? {
        guard let session, let repoName = session.gitRepoName else { return nil }
        let dirName = (session.directory as NSString).lastPathComponent
        return dirName != repoName ? dirName : nil
    }

    public init(session: Session) {
        self.session = session
        self.recallResult = nil
        self.projectsRoot = TranscriptParser.defaultProjectsRoot
    }

    public init(
        recallResult: RecallResult,
        session: Session?,
        projectsRoot: URL = TranscriptParser.defaultProjectsRoot
    ) {
        self.session = session
        self.recallResult = recallResult
        self.projectsRoot = projectsRoot
    }

    /// Rebuild a deleted transcript from the history index, scrolled to the
    /// matched message. Falls back to showing just that message when the
    /// index has nothing for the session.
    private func loadFromHistory(_ result: RecallResult) {
        loadFromHistory(agent: result.agent, sessionId: result.sessionId, matched: result)
    }

    /// Shared by History results (`matched` set: scroll to it, show it when
    /// the index is empty) and live rows of tools that keep their
    /// conversations in a database (`matched` nil: nothing to scroll to or
    /// fall back on).
    private func loadFromHistory(agent: String, sessionId: String, matched: RecallResult?) {
        isLoading = true
        let provider = historyProvider
        Task {
            let turns: [ConversationTurn]
            do {
                turns = try await provider(agent, sessionId)
            } catch {
                detailLogger.error("Loading search history for \(sessionId, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                if let matched {
                    self.error = "Couldn't load search history (\(error.localizedDescription)). The matched message:"
                    self.indexedMessage = matched.text
                } else {
                    self.error = "Couldn't load search history (\(error.localizedDescription))."
                }
                self.isLoading = false
                return
            }
            if turns.isEmpty {
                if let matched {
                    self.error = Self.historyFallbackMessage(agent: agent)
                    self.indexedMessage = matched.text
                } else {
                    self.error = "No transcript available"
                }
            } else {
                self.isRebuiltFromHistory = true
                self.initialScrollTurnId = matched.flatMap { Self.matchedTurnId(in: turns, for: $0) }
                self.turns = turns
            }
            self.isLoading = false
        }
    }

    /// The turn holding a history result's matched message, if present.
    nonisolated static func matchedTurnId(in turns: [ConversationTurn], for result: RecallResult) -> String? {
        turns.first { turn in
            switch turn {
            case .userMessage(let text, _), .assistantMessage(let text, _, _), .awaySummary(let text, _):
                return text == result.text
            }
        }?.id
    }

    /// Why a Claude history result has no transcript: Claude Code deletes
    /// transcripts older than `cleanupPeriodDays` (30 by default), while
    /// seshctl's history index keeps their text. Shared by every surface
    /// that explains a deleted transcript.
    nonisolated public static let claudeRetentionNote = "Claude Code removes transcripts after 30 days by default."

    /// Banner above a transcript rebuilt from the history index. Only Claude
    /// transcripts are known to be deleted; other agents' transcripts are
    /// just ones the detail view can't locate.
    public var rebuiltFromHistoryMessage: String {
        let tail = "Rebuilt from search history: messages only, no tool calls."
        let agent = recallResult?.agent ?? session?.tool.rawValue
        // Open WebUI and OpenCode never had a file to lose.
        if let agent, SessionTool(rawValue: agent)?.keepsConversationInDatabase == true {
            return tail
        }
        guard agent == SessionTool.claude.rawValue else {
            return "Transcript file not found. \(tail)"
        }
        return "Transcript deleted, so it can't be resumed. \(Self.claudeRetentionNote) \(tail)"
    }

    /// Shown with only the matched message, when the index has nothing else
    /// for the session.
    nonisolated static func historyFallbackMessage(agent: String) -> String {
        guard agent == SessionTool.claude.rawValue else {
            return "Transcript file not found. The matched message from search history:"
        }
        return "This transcript was deleted, so it can't be opened or resumed. \(claudeRetentionNote) Only the matched message was kept in search history:"
    }

    public func load() {
        let url: URL
        let tool: SessionTool

        if let session {
            guard let sessionURL = TranscriptParser.resolveExistingTranscript(for: session) else {
                if session.tool.keepsConversationInDatabase,
                   let conversationId = session.conversationId, !conversationId.isEmpty {
                    loadFromHistory(agent: session.tool.rawValue, sessionId: conversationId, matched: nil)
                } else {
                    error = "No transcript available"
                }
                return
            }
            url = sessionURL
            tool = session.tool
        } else if let recallResult {
            guard let resolved = TranscriptParser.resolveExistingTranscript(
                conversationId: recallResult.sessionId,
                directory: recallResult.project,
                projectsRoot: projectsRoot
            ) else {
                loadFromHistory(recallResult)
                return
            }
            url = resolved
            tool = SessionTool(rawValue: recallResult.agent) ?? .claude
        } else {
            error = "No transcript available"
            return
        }

        isLoading = true
        let fileURL = url
        let parseTool = tool
        Task {
            do {
                let parsed = try await Task.detached {
                    let data = try Data(contentsOf: fileURL)
                    let turns = try TranscriptParser.parse(data: data, tool: parseTool)
                    return turns
                }.value
                self.turns = parsed
                self.isLoading = false
            } catch {
                self.error = "Failed to parse transcript: \(error.localizedDescription)"
                self.isLoading = false
            }
        }
    }

    public func enterSearch() {
        isSearching = true
        searchQuery = ""
        searchMatches = []
        currentMatchIndex = -1
    }

    public func exitSearch() {
        isSearching = false
        searchQuery = ""
        searchMatches = []
        currentMatchIndex = -1
    }

    public func updateSearch() {
        guard !searchQuery.isEmpty else {
            searchMatches = []
            currentMatchIndex = -1
            return
        }

        var matches: [SearchMatch] = []

        for (index, turn) in turns.enumerated() {
            let text: String
            switch turn {
            case .userMessage(let t, _): text = t
            case .assistantMessage(let t, _, _): text = t
            case .awaySummary(let t, _): text = t
            }

            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(of: searchQuery, options: .caseInsensitive, range: searchStart..<text.endIndex) {
                matches.append(SearchMatch(turnIndex: index, turnId: turn.id, range: range))
                searchStart = range.upperBound
            }
        }

        searchMatches = matches
        if matches.isEmpty {
            currentMatchIndex = -1
        } else {
            currentMatchIndex = 0
            scrollToCurrentMatch()
        }
    }

    public func nextMatch() {
        guard !searchMatches.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex + 1) % searchMatches.count
        scrollToCurrentMatch()
    }

    public func previousMatch() {
        guard !searchMatches.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex - 1 + searchMatches.count) % searchMatches.count
        scrollToCurrentMatch()
    }

    public func appendSearchCharacter(_ char: String) {
        searchQuery += char
        updateSearch()
    }

    public func deleteSearchCharacter() {
        guard !searchQuery.isEmpty else { return }
        searchQuery.removeLast()
        updateSearch()
    }

    public func deleteSearchWord() {
        guard !searchQuery.isEmpty else { return }
        while searchQuery.last?.isWhitespace == true { searchQuery.removeLast() }
        while let last = searchQuery.last, !last.isWhitespace { searchQuery.removeLast() }
        updateSearch()
    }

    public func clearSearchQuery() {
        searchQuery = ""
        updateSearch()
    }

    /// Returns the range of the current match if it belongs to the given turn.
    public func currentMatchRange(for turnId: String) -> Range<String.Index>? {
        guard currentMatchIndex >= 0, currentMatchIndex < searchMatches.count else { return nil }
        let match = searchMatches[currentMatchIndex]
        guard match.turnId == turnId else { return nil }
        return match.range
    }

    private func scrollToCurrentMatch() {
        guard currentMatchIndex >= 0, currentMatchIndex < searchMatches.count else { return }
        let match = searchMatches[currentMatchIndex]

        // Estimate vertical position of the match within the turn using character offset.
        let text: String
        switch turns[match.turnIndex] {
        case .userMessage(let t, _): text = t
        case .assistantMessage(let t, _, _): text = t
        case .awaySummary(let t, _): text = t
        }
        let charOffset = text.distance(from: text.startIndex, to: match.range.lowerBound)
        let totalChars = text.count
        let fraction = totalChars > 0 ? CGFloat(charOffset) / CGFloat(totalChars) : 0
        scrollAnchor = UnitPoint(x: 0, y: fraction)

        scrollToTurnId = match.turnId
    }
}
