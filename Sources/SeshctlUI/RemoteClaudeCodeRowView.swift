import SwiftUI
import SeshctlCore

/// Row view for a single cloud `RemoteClaudeCodeSession`. Mirrors the local
/// `SessionRowView` shape from Unit 5 of the Gmail-style row layout — same
/// `ResultRowLayout` slots, same line-1 `SenderText` + preview pattern, same
/// trailing-accessory slot — and swaps in remote-specific data sources so
/// local and remote rows sit in the same grid with identical visual grammar.
///
/// - Line 1: `SenderText(senderDisplay)` + preview slot. `senderDisplay` is
///   sourced from `repoUrl` (`Remote` fallback) via the helper in
///   `RemoteClaudeCodeSession+Display.swift`. The preview is always
///   `.reply(title)` — remote sessions have no `lastReply` / `lastAsk`
///   conversation chain, so R3's italic priority chain doesn't apply.
/// - Line 2: `cloud.fill` glyph + `branches[0]`. When `branches` is empty,
///   `branchDisplay` is nil and the entire line collapses to `EmptyView()`
///   (per R11) so the row reads as single-line. Gated on
///   `showCloudAffordances` so users without a claude.ai connection don't
///   see cloud chrome — though in practice remote rows only render when the
///   user has connected, so this defaults to `true`.
/// - Right side: the Claude desktop app's icon when it's installed
///   (`hostApp`, from `HostAppResolver.claudeDesktopApp()`), since Enter
///   opens the session there; no corner badge, which would repeat it.
///   Without the app, a `globe` SF Symbol + Claude corner badge via
///   `BadgedIcon`, since Enter opens claude.ai in the browser. The cloud
///   glyph on line 2 is what marks the row as remote either way.
/// - Status dot: derived via `StatusKind.forRemote(...)`. The shared
///   `AnimatedStatusDot` renders pulse / ping / solid / hollow / dim per
///   `StatusKind`'s decisions.
/// - Stale rows dim at the row-opacity tier (per R12a): the body picks up
///   `.opacity(0.6)` when `isStale` so the dimming reads as inactive-row
///   chrome rather than line-1 typography. Italic on line 1 is reserved for
///   R3's `.userPrompt` / `.statusHint` cases — neither of which applies
///   to remote rows.
public struct RemoteClaudeCodeRowView: View {
    public let session: RemoteClaudeCodeSession
    public let isSelected: Bool
    public let isUnread: Bool
    public let isStale: Bool
    /// Whether to render the line-2 `cloud.fill` glyph. Mirrors the gating
    /// used by `SessionRowView` for the laptop/cloud trio: when the user
    /// hasn't connected claude.ai there's no cloud chrome anywhere. Remote
    /// rows only surface when a connection exists, so this defaults to
    /// `true` — but the parameter exists so callers can suppress the glyph
    /// in preview / test contexts and so the gating contract is explicit.
    public let showCloudAffordances: Bool
    /// The Claude desktop app, when installed: rendered in the icon slot in
    /// place of the globe. `nil` keeps the globe + badge.
    public let hostApp: HostAppInfo?
    /// Whether to render the agent-kind corner badge over the globe glyph.
    /// Suppressed when the visible row list only contains a single agent
    /// kind. Mirrors the same flag on `SessionRowView`; driven by
    /// `SessionListViewModel.hasMultipleAgentTypes`.
    public let showAgentBadge: Bool
    /// Most recent assistant text for this remote session, if known.
    /// Sourced from `ClaudeCodeConnectionStore.remoteAwaySummariesById` at the
    /// row's construction site. Nil means we haven't fetched yet OR the
    /// session has no assistant turn — either way the row falls through to
    /// `.reply(title)`. See `RemoteClaudeCodeSession.previewContent(awaySummary:)`.
    public let awaySummary: String?
    /// The session's model, shown as a pill beside the headline (compact) or
    /// left of the icon (stacked layouts). Sourced from
    /// `SessionListViewModel.modelPill(for:)`.
    public let modelPill: ModelPill?
    /// How yesterday-bucket timestamps render in the row's age slot — see
    /// `SessionAgeDisplay.YesterdayStyle`. Driven by the parent view: the
    /// time-sorted inbox passes `.timeOfDay`, the repo-grouped tree view
    /// passes `.relativeDay`.
    public let yesterdayStyle: SessionAgeDisplay.YesterdayStyle

    public init(
        session: RemoteClaudeCodeSession,
        isSelected: Bool = false,
        isUnread: Bool = false,
        isStale: Bool = false,
        showCloudAffordances: Bool = true,
        hostApp: HostAppInfo? = nil,
        showAgentBadge: Bool = true,
        awaySummary: String? = nil,
        modelPill: ModelPill? = nil,
        yesterdayStyle: SessionAgeDisplay.YesterdayStyle = .date
    ) {
        self.session = session
        self.isSelected = isSelected
        self.isUnread = isUnread
        self.isStale = isStale
        self.showCloudAffordances = showCloudAffordances
        self.hostApp = hostApp
        self.showAgentBadge = showAgentBadge
        self.awaySummary = awaySummary
        self.modelPill = modelPill
        self.yesterdayStyle = yesterdayStyle
    }

    public var body: some View {
        RemoteSessionRow(
            agent: .claude, repo: DisplayRow.repoShortName(from: session.repoUrl) ?? "",
            senderDisplay: session.senderDisplay, branchDisplay: session.branchDisplay,
            compactHeadline: session.compactHeadline, preview: session.previewContent(awaySummary: awaySummary),
            lastEventAt: session.lastEventAt, yesterdayStyle: yesterdayStyle,
            statusKind: .forRemote(workerStatus: session.workerStatus, connectionStatus: session.connectionStatus, isStale: isStale),
            isSelected: isSelected, isUnread: isUnread, isStale: isStale,
            showCloudAffordances: showCloudAffordances, hostApp: hostApp,
            badge: showAgentBadge && hostApp == nil ? AgentBadgeSpec.forRemote(model: session.model) : nil,
            awaySummary: awaySummary, modelPill: modelPill
        )
    }
}

/// Claude and Codex supply the data. Every layout and accessory is shared.
struct RemoteSessionRow: View {
    let agent: SessionTool
    let repo: String
    let senderDisplay: String
    let branchDisplay: String?
    let compactHeadline: String
    let preview: PreviewContent
    let lastEventAt: Date
    let yesterdayStyle: SessionAgeDisplay.YesterdayStyle
    let statusKind: StatusKind
    let isSelected: Bool
    let isUnread: Bool
    let isStale: Bool
    let showCloudAffordances: Bool
    let hostApp: HostAppInfo?
    let badge: AgentBadgeSpec?
    let awaySummary: String?
    let modelPill: ModelPill?

    @AppStorage(AppearanceDefaults.repoAccentBarKey) private var repoAccentBarEnabled: Bool = AppearanceDefaults.repoAccentBarDefault
    @AppStorage(AppearanceDefaults.rowLayoutKey) private var rowLayout: RowLayout = AppearanceDefaults.rowLayoutDefault

    var body: some View {
        ResultRowLayout(
            status: { AnimatedStatusDot(kind: statusKind, age: ageDisplay.bucket) },
            ageDisplay: ageDisplay,
            content: { mainContent },
            hostApp: hostApp,
            // Without the Claude desktop app the session opens on claude.ai —
            // use a neutral globe glyph so we don't imply a specific browser.
            hostAppSystemSymbol: hostApp == nil ? "globe" : nil,
            // Accent bar doubles as the unread marker. When per-repo
            // coloring is on, paint the bar with the repo's hashed accent;
            // when it's off, fall back to neutral orange so unread rows
            // still get their strongest left-edge cue. Stale rows always
            // suppress the bar — staleness implies the row's chrome should
            // recede regardless of unread state.
            accentColor: unreadAccentColor,
            onDetail: nil,
            // The Claude app icon already says "Claude"; the badge only
            // marks the agent on the bare globe.
            hostAppBadge: badge,
            iconAccessibilityLabel: Session.accessibilityLabel(hostApp: hostApp, agent: agent),
            isUnread: isUnread,
            // Mirrors `SessionRowView`: compact puts the model beside the
            // headline and the repo label out here.
            modelPill: rowLayout == .compact ? nil : modelPill,
            trailingLabel: rowLayout == .compact && compactHeadline != senderDisplay
                ? (senderDisplay, compactLabelColor) : nil
        )
        // Stale-row dimming lives at the row-opacity tier (R12a). Line-1
        // italic is reserved for R3's userPrompt/statusHint cases — which
        // remote rows never hit — so the body styling stays regular and
        // staleness reads through opacity instead.
        .opacity(isStale ? 0.6 : 1.0)
    }

    /// Accent-bar color for the unread marker. Mirrors the local-row helper
    /// in `SessionRowView`, with the additional remote-only guard that
    /// stale rows never paint the bar (staleness already dims the row;
    /// adding an accent bar reads as conflicting signal).
    private var unreadAccentColor: Color? {
        guard isUnread && !isStale else { return nil }
        if repoAccentBarEnabled, let repoColor = repoAccentColor(for: repo) {
            return repoColor
        }
        return .orange
    }

    private var ageDisplay: SessionAgeDisplay {
        SessionAgeDisplay(timestamp: lastEventAt, yesterdayStyle: yesterdayStyle)
    }

    private var cloudMarker: some View {
        Image(systemName: "cloud.fill")
            .font(.footnote)
            .foregroundStyle(.tertiary)
            .help(agent == .codex ? "Runs on a connected machine" : "Runs on claude.ai only")
    }

    /// Branches between the row layouts. Mirrors the same setting on
    /// `SessionRowView` so local and remote rows stay visually consistent
    /// under every layout.
    @ViewBuilder
    private var mainContent: some View {
        switch rowLayout {
        case .compact: compactContent
        case .stacked: stackedContent
        case .twoColumn: legacyContent
        }
    }

    /// Compact one-line content mirroring `SessionRowView.compactContent`.
    /// The claude.ai session title is the headline, followed by the model
    /// pill; the accent-colored repo name sits at the far right
    /// (`ResultRowLayout.trailingLabel`). Only a fetched recap (`awaySummary`)
    /// fills the message slot: the preview chain's `.reply(title)` fallback
    /// would just repeat the headline.
    @ViewBuilder
    private var compactContent: some View {
        let headline = compactHeadline
        let recap = awaySummary.nonEmpty.map { PreviewContent.awaySummary($0) }
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(headline)
                    .font(.system(size: 16, weight: isUnread ? .bold : .semibold))
                    .foregroundStyle(compactHeadlineColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                    .help(branchDisplay ?? senderDisplay)

                if let modelPill {
                    ModelPillView(pill: modelPill)
                }

                if showCloudAffordances {
                    cloudMarker
                }

                if !isSelected, let recap {
                    Text(recap.compactSingleLine)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            if isSelected, let recap {
                Text(recap.compactText)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .truncationMode(.tail)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.15), value: isSelected)
    }

    /// Headline color in the compact layout. Mirrors
    /// `SessionRowView.compactHeadlineColor`.
    private var compactHeadlineColor: Color {
        isUnread ? .primary : Color.primary.opacity(0.62)
    }

    /// Label color in the compact layout. Mirrors
    /// `SessionRowView.compactLabelColor`.
    private var compactLabelColor: Color {
        if repoAccentBarEnabled, let color = repoAccentColor(for: repo) {
            return color
        }
        return .secondary
    }

    /// Single-column stacked row content mirroring
    /// `SessionRowView.stackedContent`: sender (line 1), cloud + branch
    /// subtitle (line 2), and the chat preview (line 3+) all flow vertically
    /// in one column that spans the full content width.
    @ViewBuilder
    private var stackedContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                SenderText(display: senderDisplay, isUnread: isUnread, isStacked: true)
                    .foregroundStyle(senderColor(for: repo))
                if isUnread {
                    UnreadPill()
                }
            }
            .fontWeight(.bold)

            subtitleRow(stacked: true)
                .fontWeight(isUnread ? .bold : .regular)

            previewView
                .padding(.top, 6)
                .opacity(isUnread ? 1.0 : 0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Legacy two-column content mirroring
    /// `SessionRowView.legacyContent`. Sender + branch sit at a fixed
    /// 180pt column on the left; preview occupies the remaining width.
    @ViewBuilder
    private var legacyContent: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    SenderText(display: senderDisplay, isUnread: isUnread, isStacked: false)
                        .foregroundStyle(senderColor(for: repo))
                    if isUnread {
                        UnreadPill()
                    }
                }
                subtitleRow(stacked: false)
            }
            .fontWeight(isUnread ? .bold : .regular)
            .frame(width: SenderColumnLayout.width, alignment: .leading)

            previewView
                .opacity(isUnread ? 1.0 : 0.6)
        }
    }

    /// Chat-preview column. Remote sessions resolve to either `.awaySummary`
    /// (when the connection store has a cached claude.ai recap for this
    /// session — see `previewContent(awaySummary:)` on
    /// `RemoteClaudeCodeSession`) or `.reply(title)` as the fallback. The
    /// `.userPrompt` and `.statusHint` cases are handled here for
    /// exhaustiveness only — remote sessions have no `lastReply` /
    /// `lastAsk` priority chain that would surface them — keeping the
    /// typography mapping consistent with `SessionRowView.previewView`
    /// (15pt title3, bold-on-unread).
    ///
    /// Plain preview column — the unread pill moved up next to the sender
    /// (line 1), mirroring `SessionRowView.previewView`, so wrapped preview
    /// lines flow flush against the column edge.
    @ViewBuilder
    private var previewView: some View {
        previewText
            .lineLimit(4)
            .truncationMode(.tail)
            // Mirrors SessionRowView's eyeballed preview line spacing.
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var previewText: some View {
        switch preview {
        case .reply(let text):
            Text(text)
                .font(.title3)
                .fontWeight(isUnread ? previewUnreadWeight : .regular)
                .foregroundStyle(.primary)
        case .userPrompt(let text):
            Text("You: " + text)
                .font(.title3)
                .fontWeight(isUnread ? previewUnreadWeight : .regular)
                .italic()
                .foregroundStyle(.secondary)
        case .statusHint(let text):
            Text(text)
                .font(.title3)
                .italic()
                .foregroundStyle(.tertiary)
        case .awaySummary(let text):
            // The claude.ai assistant-text recap fetched via
            // `ClaudeCodeConnectionStore.remoteAwaySummariesById` (per-session
            // cache populated by per-session `/events` calls). Rendered with
            // a leading clock glyph and the same `.title3` / bold-on-unread
            // typography as local rows so remote recaps read identically.
            (
                Text(Image(systemName: "clock")).foregroundColor(.secondary)
                + Text(" ")
                + Text(text)
            )
                .font(.title3)
                .fontWeight(isUnread ? previewUnreadWeight : .regular)
                .foregroundStyle(.primary)
        }
    }

    /// Unread preview font weight. Legacy mode uses `.bold` to preserve
    /// the pre-stacked-layout shipped behavior; stacked mode picks
    /// `.semibold` so the preview doesn't compete with the always-bold
    /// sender heading. Mirrors `SessionRowView.previewUnreadWeight`.
    private var previewUnreadWeight: Font.Weight {
        switch rowLayout {
        case .stacked: return .semibold
        case .twoColumn: return .bold
        // Compact sets its own weights; this only feeds the stacked layouts.
        case .compact: return .bold
        }
    }

    /// Line 2: `cloud.fill` prefix glyph + branch. Constrained to the
    /// sender column's fixed width via the parent VStack `.frame`, so long
    /// branches ellipsize cleanly. Renders nothing when `branchDisplay`
    /// is nil so the row reads as single-line (R11). `stacked` selects
    /// the font size — legacy mode matches the sender at 13/14pt, stacked
    /// demotes to 11/12pt.
    @ViewBuilder
    private func subtitleRow(stacked: Bool) -> some View {
        if let branch = branchDisplay, !branch.isEmpty {
            HStack(spacing: 4) {
                if showCloudAffordances {
                    cloudMarker
                }
                Text(branch)
                    .font(.system(size: SenderColumnLayout.subtitleSize(isUnread: isUnread, stacked: stacked), design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else {
            EmptyView()
        }
    }

    /// Sender (repo name) color. When per-repo color coding is on, picks
    /// up the repo accent so rows from the same repo cluster visually;
    /// otherwise falls back to `.primary` so the sender keeps its
    /// row-heading treatment. The branch slot stays `.secondary` either
    /// way — only the repo-name field carries the accent.
    private func senderColor(for repoName: String?) -> Color {
        if repoAccentBarEnabled, let color = repoAccentColor(for: repoName) {
            return color
        }
        return .primary
    }
}

extension RemoteSessionRow {
    init(thread: RemoteCodexThread, yesterdayStyle: SessionAgeDisplay.YesterdayStyle,
         isSelected: Bool, hostApp: HostAppInfo?, showAgentBadge: Bool) {
        self.init(
            agent: .codex, repo: thread.folder ?? "",
            senderDisplay: thread.folder ?? "Remote", branchDisplay: thread.branch,
            compactHeadline: thread.title, preview: .reply(thread.title),
            lastEventAt: thread.updatedAt, yesterdayStyle: yesterdayStyle,
            statusKind: thread.isRecent ? .idle : .completed,
            isSelected: isSelected, isUnread: false, isStale: false,
            showCloudAffordances: true, hostApp: hostApp,
            badge: showAgentBadge && hostApp == nil ? AgentBadgeSpec.forAgent(.codex) : nil,
            awaySummary: nil, modelPill: nil
        )
    }
}
