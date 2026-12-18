/**
 * [INPUT]: Uses the source checkpoint identity, approved user text, a read-only Git summary and whether files must be reattached on recovery.
 * [OUTPUT]: Builds a bounded draft and binds it to the approved destination in an unsent or auto-start handoff intent.
 * [POS]: Converts the runtime handoff preview into the data Core can persist and restore.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

struct LimitHandoff: Sendable {
    let sourceThreadID: UUID
    let checkpointID: UUID
    let provider: ProviderKind
    let sourceAccountID: UUID?
    let completedTools: Int
    let gitState: String

    func intent(to accountID: UUID, destinationThreadID: UUID, objective: String, remaining: String,
                sourceProviderSessionID: String, accountHomePaths: [String] = [],
                autoStart: Bool = false, requiresAttachmentReview: Bool = false, visitedAccountIDs: [UUID] = [],
                destinationPrincipal: ProviderAccountPrincipal? = nil) -> ContinuationHandoffIntent? {
        guard accountID != sourceAccountID,
              !sourceProviderSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ContinuationHandoffIntent(sourceThreadID: sourceThreadID, sourceCheckpointID: checkpointID,
            destinationThreadID: destinationThreadID, destinationAccountID: accountID, destinationProvider: provider,
            draftText: draft(objective: objective, remaining: remaining,
                             excluding: [sourceProviderSessionID] + accountHomePaths),
            autoStart: autoStart,
            requiresAttachmentReview: requiresAttachmentReview,
            visitedAccountIDs: visitedAccountIDs,
            destinationPrincipal: destinationPrincipal)
    }

    func draft(objective: String, remaining: String, excluding secrets: [String] = []) -> String {
        let cleanObjective = Self.safeText(objective, excluding: secrets)
        let cleanRemaining = Self.safeText(remaining, excluding: secrets)
        let cleanGitState = gitState.range(of: #"\AHEAD (?:[0-9a-f]{12}|unavailable), [0-9]{1,19} changed paths\.\z"#,
                                            options: .regularExpression) != nil
            ? gitState : "Git status is unavailable."
        return """
        Objective: \(cleanObjective)

        Completed work: The source turn recorded \(max(0, completedTools)) completed tool operations.

        Remaining work: \(cleanRemaining.isEmpty ? "Review the workspace and determine what remains." : cleanRemaining)

        Source Git state: \(cleanGitState)
        """
    }

    private static func safeText(_ value: String, excluding secrets: [String]) -> String {
        let sanitized = ContinuationHandoffIntent.sanitized(value, excluding: secrets)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(String.UnicodeScalarView(sanitized.unicodeScalars.prefix(2_000)))
    }
}
