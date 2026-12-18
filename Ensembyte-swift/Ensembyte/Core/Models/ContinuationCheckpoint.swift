/**
 * [INPUT]: Uses TurnStatus, Foundation identifiers and dates, provider account capabilities, and GitHubError redaction.
 * [OUTPUT]: Persists continuation waits, send claims, and approved handoffs to a new thread or a replacement account on the source thread.
 * [POS]: Supplies ThreadDocument with source transitions and a review flag for attachments held only in memory.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

struct ContinuationHandoffIntent: Codable, Equatable, Sendable {
    static let maxVisitedAccounts = 16

    let sourceThreadID: UUID
    let sourceCheckpointID: UUID
    let destinationThreadID: UUID
    let destinationAccountID: UUID
    let destinationProvider: ProviderKind
    let draftText: String
    let autoStart: Bool
    let requiresAttachmentReview: Bool
    let visitedAccountIDs: [UUID]
    let destinationPrincipal: ProviderAccountPrincipal?

    var continuesInSourceThread: Bool { destinationThreadID == sourceThreadID }

    private enum CodingKeys: String, CodingKey {
        case sourceThreadID, sourceCheckpointID, destinationThreadID, destinationAccountID
        case destinationProvider, draftText, autoStart, requiresAttachmentReview, visitedAccountIDs, destinationPrincipal
    }

    init?(sourceThreadID: UUID, sourceCheckpointID: UUID, destinationThreadID: UUID,
          destinationAccountID: UUID, destinationProvider: ProviderKind, draftText: String,
          autoStart: Bool = false, requiresAttachmentReview: Bool = false, visitedAccountIDs: [UUID] = [],
          destinationPrincipal: ProviderAccountPrincipal? = nil) {
        guard destinationThreadID != sourceThreadID || autoStart, destinationProvider.supportsAccounts,
              draftText.utf8.count <= 17_000,
              !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              Self.sanitized(draftText) == draftText,
              visitedAccountIDs.count <= Self.maxVisitedAccounts,
              Set(visitedAccountIDs).count == visitedAccountIDs.count,
              !visitedAccountIDs.contains(destinationAccountID) else { return nil }
        self.sourceThreadID = sourceThreadID
        self.sourceCheckpointID = sourceCheckpointID
        self.destinationThreadID = destinationThreadID
        self.destinationAccountID = destinationAccountID
        self.destinationProvider = destinationProvider
        self.draftText = draftText
        self.autoStart = autoStart
        self.requiresAttachmentReview = requiresAttachmentReview
        self.visitedAccountIDs = visitedAccountIDs
        self.destinationPrincipal = destinationPrincipal
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let autoStart = try container.decodeIfPresent(Bool.self, forKey: .autoStart) ?? false
        let text = try container.decode(String.self, forKey: .draftText)
        let source = try container.decode(UUID.self, forKey: .sourceThreadID)
        let destination = try container.decode(UUID.self, forKey: .destinationThreadID)
        // পুরনো ম্যানুয়াল হ্যান্ডঅফে শুধু অ্যাপের তৈরি বাক্যে ফাইলের সংখ্যা ছিল।
        let review = try container.decodeIfPresent(Bool.self, forKey: .requiresAttachmentReview)
            ?? (autoStart && source != destination && text.contains("Follow-up request: ")
                && text.range(of: #" (?:\([1-9]\d* attached files?\)|Inspect the [1-9]\d* attached files? and continue\.)(?:\n|$)"#,
                              options: .regularExpression) != nil)
        let visited = try container.decodeIfPresent([UUID].self, forKey: .visitedAccountIDs) ?? []
        let principal = try container.decodeIfPresent(ProviderAccountPrincipal.self, forKey: .destinationPrincipal)
        guard let intent = try Self(
            sourceThreadID: source,
            sourceCheckpointID: container.decode(UUID.self, forKey: .sourceCheckpointID),
            destinationThreadID: destination,
            destinationAccountID: container.decode(UUID.self, forKey: .destinationAccountID),
            destinationProvider: container.decode(ProviderKind.self, forKey: .destinationProvider),
            draftText: text,
            autoStart: autoStart,
            requiresAttachmentReview: review,
            visitedAccountIDs: visited,
            destinationPrincipal: principal
        ) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Invalid continuation handoff intent"))
        }
        self = intent
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceThreadID, forKey: .sourceThreadID)
        try container.encode(sourceCheckpointID, forKey: .sourceCheckpointID)
        try container.encode(destinationThreadID, forKey: .destinationThreadID)
        try container.encode(destinationAccountID, forKey: .destinationAccountID)
        try container.encode(destinationProvider, forKey: .destinationProvider)
        try container.encode(draftText, forKey: .draftText)
        if autoStart {
            try container.encode(true, forKey: .autoStart)
        }
        if requiresAttachmentReview || (autoStart && !continuesInSourceThread) {
            try container.encode(requiresAttachmentReview, forKey: .requiresAttachmentReview)
        }
        if !visitedAccountIDs.isEmpty {
            try container.encode(visitedAccountIDs, forKey: .visitedAccountIDs)
        }
        if let destinationPrincipal {
            try container.encode(destinationPrincipal, forKey: .destinationPrincipal)
        }
    }

    func makeDestinationDocument() -> ThreadDocument {
        var document = ThreadDocument(threadID: destinationThreadID)
        document.handoffDraft = self
        if !visitedAccountIDs.isEmpty {
            document.handoffVisitedAccountIDs = visitedAccountIDs
        }
        return document
    }

    private static let sanitizationRegexRules: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(String, String)] = [
            (#"(?is)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"#, "[redacted]"),
            (#"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#, "[redacted]"),
            (#"(?i)\b(?:postgres|postgresql|mysql|mongodb(?:\+srv)?|redis|amqps?|nats)://[^\s"'<>]+"#, "[redacted]"),
            (#"(?i)\b(?:sk-|xox[baprs]-)[A-Za-z0-9_-]{8,}"#, "[redacted]"),
            (#"(?i)\b([A-Z0-9_.-]*(?:api[_-]?key|access[_-]?key(?:[_-]?id)?|token|secret|password|credential|_HOME|CONFIG_DIR)[A-Z0-9_.-]*)["']?[^\S\r\n]*[:=][^\S\r\n]*(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s,;]+)"#, "$1: [redacted]"),
            (#"(?i)["'`](?:file://|~?/)[^"'\r\n`]+["'`]|(?<![\p{L}\p{N}_./+-])(?:file://|~?/(?!/))[^\s"'<>\x60]+"#, "[redacted path]")
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, template)
        }
    }()

    static func sanitized(_ text: String, excluding secrets: [String] = []) -> String {
        let knownValuesRemoved = secrets.filter { !$0.isEmpty }.reduce(text) { result, value in
            result.replacingOccurrences(of: value, with: "[redacted]", options: .caseInsensitive)
        }
        return Self.sanitizationRegexRules.reduce(GitHubError.redact(knownValuesRemoved, secrets: secrets)) { result, rule in
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            return rule.regex.stringByReplacingMatches(in: result, range: range, withTemplate: rule.template)
        }
    }

    fileprivate func matches(_ checkpoint: ContinuationCheckpoint) -> Bool {
        sourceCheckpointID == checkpoint.id
            && destinationProvider == checkpoint.provider
            && destinationAccountID != checkpoint.accountID
            && draftText.range(of: checkpoint.providerSessionID, options: .caseInsensitive) == nil
    }
}

struct ContinuationCheckpoint: Codable, Equatable, Sendable {
    struct Owner: Equatable, Sendable {
        let provider: ProviderKind
        let accountID: UUID?
        let providerSessionID: String
        var principal: ProviderAccountPrincipal? = nil
    }

    enum State: Equatable, Sendable {
        case waiting
        case claimed(continuationTurnID: UUID)
        case cancelled
        case completed
    }

    enum Decision: Equatable, Sendable {
        case ineligible
        case waiting(until: Date?)
        case readyToClaim
        case recoveryRequired(continuationTurnID: UUID)
    }

    let id: UUID
    let sourceTurnID: UUID
    let provider: ProviderKind
    let accountID: UUID?
    let providerSessionID: String
    let principal: ProviderAccountPrincipal?
    let waitDeadline: Date?
    let expiresAt: Date?
    private(set) var state: State = .waiting
    private(set) var approvedHandoff: ContinuationHandoffIntent?
    private var handoffDraftCreated = false

    var pendingHandoff: ContinuationHandoffIntent? {
        handoffDraftCreated ? nil : approvedHandoff
    }

    var owner: Owner {
        Owner(provider: provider, accountID: accountID, providerSessionID: providerSessionID, principal: principal)
    }

    init(id: UUID, sourceTurnID: UUID, provider: ProviderKind, accountID: UUID?, providerSessionID: String,
         waitDeadline: Date?, expiresAt: Date?, principal: ProviderAccountPrincipal? = nil) {
        self.id = id
        self.sourceTurnID = sourceTurnID
        self.provider = provider
        self.accountID = accountID
        self.providerSessionID = providerSessionID
        self.principal = principal
        self.waitDeadline = waitDeadline
        self.expiresAt = expiresAt
    }

    func decision(at date: Date, expectedOwner: Owner) -> Decision {
        switch state {
        case .claimed(let continuationTurnID):
            // The send outcome stays uncertain even after expiry or an owner change.
            return .recoveryRequired(continuationTurnID: continuationTurnID)
        case .cancelled, .completed:
            return .ineligible
        case .waiting:
            guard owner == expectedOwner, hasProviderSession, hasFiniteDates,
                  date.timeIntervalSinceReferenceDate.isFinite else { return .ineligible }
            if let expiresAt, date >= expiresAt { return .ineligible }
            guard let waitDeadline, date >= waitDeadline else { return .waiting(until: waitDeadline) }
            return .readyToClaim
        }
    }

    @discardableResult
    mutating func claim(continuationTurnID: UUID, at date: Date, expectedOwner: Owner) -> Bool {
        guard continuationTurnID != sourceTurnID,
              decision(at: date, expectedOwner: expectedOwner) == .readyToClaim else { return false }
        state = .claimed(continuationTurnID: continuationTurnID)
        return true
    }

    @discardableResult
    mutating func cancel(expectedOwner: Owner) -> Bool {
        guard state == .waiting, owner == expectedOwner else { return false }
        state = .cancelled
        return true
    }

    @discardableResult
    mutating func approveHandoff(_ intent: ContinuationHandoffIntent, expectedOwner: Owner) -> ContinuationHandoffIntent? {
        guard owner == expectedOwner, hasProviderSession, hasFiniteDates, intent.matches(self) else { return nil }
        if let approvedHandoff {
            guard approvedHandoff.sourceThreadID == intent.sourceThreadID,
                  approvedHandoff.destinationAccountID == intent.destinationAccountID else { return nil }
            return approvedHandoff
        }
        guard state == .waiting else { return nil }
        state = .cancelled
        approvedHandoff = intent
        return intent
    }

    @discardableResult
    mutating func markHandoffDraftCreated(destinationThreadID: UUID) -> Bool {
        guard approvedHandoff?.destinationThreadID == destinationThreadID else { return false }
        handoffDraftCreated = true
        return true
    }

    @discardableResult
    mutating func complete(continuationTurnID: UUID, expectedOwner: Owner, status: TurnStatus = .completed) -> Bool {
        guard state == .claimed(continuationTurnID: continuationTurnID), owner == expectedOwner else { return false }
        switch status {
        case .completed: state = .completed
        case .failed: state = .cancelled
        case .running, .interrupted: return false
        }
        return true
    }

    private var hasProviderSession: Bool {
        !providerSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasFiniteDates: Bool {
        (waitDeadline?.timeIntervalSinceReferenceDate.isFinite ?? true)
            && (expiresAt?.timeIntervalSinceReferenceDate.isFinite ?? true)
    }
}

extension ContinuationCheckpoint {
    private static let schemaVersion = 1

    private enum CodingKeys: String, CodingKey {
        case version, id, sourceTurnID, provider, accountID, providerSessionID, principal
        case waitDeadline, expiresAt, state, continuationTurnID
        case approvedHandoff, handoffDraftCreated
    }

    private enum StoredState: String, Codable {
        case waiting, claimed, cancelled, completed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .version) == Self.schemaVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container,
                                                   debugDescription: "Unsupported continuation checkpoint version")
        }

        // A null account ID explicitly identifies a session without a configured account.
        guard container.contains(.accountID) else {
            throw DecodingError.keyNotFound(CodingKeys.accountID, .init(codingPath: container.codingPath,
                                                              debugDescription: "Missing account identity"))
        }

        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            sourceTurnID: try container.decode(UUID.self, forKey: .sourceTurnID),
            provider: try container.decode(ProviderKind.self, forKey: .provider),
            accountID: try container.decodeIfPresent(UUID.self, forKey: .accountID),
            providerSessionID: try container.decode(String.self, forKey: .providerSessionID),
            waitDeadline: try container.decodeIfPresent(Date.self, forKey: .waitDeadline),
            expiresAt: try container.decodeIfPresent(Date.self, forKey: .expiresAt),
            principal: try container.decodeIfPresent(ProviderAccountPrincipal.self, forKey: .principal)
        )

        guard hasProviderSession else {
            throw DecodingError.dataCorruptedError(forKey: .providerSessionID, in: container,
                                                   debugDescription: "Missing provider session ID")
        }
        guard hasFiniteDates else {
            throw DecodingError.dataCorruptedError(forKey: .waitDeadline, in: container,
                                                   debugDescription: "Non-finite continuation checkpoint date")
        }

        let storedState = try container.decode(StoredState.self, forKey: .state)
        let continuationTurnID = try container.decodeIfPresent(UUID.self, forKey: .continuationTurnID)
        switch (storedState, continuationTurnID) {
        case (.waiting, nil): state = .waiting
        case (.claimed, let turnID?) where turnID != sourceTurnID: state = .claimed(continuationTurnID: turnID)
        case (.cancelled, nil): state = .cancelled
        case (.completed, nil): state = .completed
        default:
            throw DecodingError.dataCorruptedError(forKey: .continuationTurnID, in: container,
                                                   debugDescription: "Invalid continuation turn ID for checkpoint state")
        }
        if let intent = try container.decodeIfPresent(ContinuationHandoffIntent.self, forKey: .approvedHandoff) {
            guard state == .cancelled, intent.matches(self) else {
                throw DecodingError.dataCorruptedError(forKey: .approvedHandoff, in: container,
                                                       debugDescription: "Handoff does not match the cancelled checkpoint")
            }
            approvedHandoff = intent
        }
        handoffDraftCreated = try container.decodeIfPresent(Bool.self, forKey: .handoffDraftCreated) ?? false
        if handoffDraftCreated, approvedHandoff == nil {
            throw DecodingError.dataCorruptedError(forKey: .handoffDraftCreated, in: container,
                                                   debugDescription: "Destination draft requires an approved handoff")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.schemaVersion, forKey: .version)
        try container.encode(id, forKey: .id)
        try container.encode(sourceTurnID, forKey: .sourceTurnID)
        try container.encode(provider, forKey: .provider)
        try container.encode(accountID, forKey: .accountID)
        try container.encode(providerSessionID, forKey: .providerSessionID)
        try container.encodeIfPresent(principal, forKey: .principal)
        try container.encodeIfPresent(waitDeadline, forKey: .waitDeadline)
        try container.encodeIfPresent(expiresAt, forKey: .expiresAt)
        try container.encodeIfPresent(approvedHandoff, forKey: .approvedHandoff)
        if handoffDraftCreated {
            try container.encode(true, forKey: .handoffDraftCreated)
        }

        switch state {
        case .waiting:
            try container.encode(StoredState.waiting, forKey: .state)
        case .claimed(let continuationTurnID):
            try container.encode(StoredState.claimed, forKey: .state)
            try container.encode(continuationTurnID, forKey: .continuationTurnID)
        case .cancelled:
            try container.encode(StoredState.cancelled, forKey: .state)
        case .completed:
            try container.encode(StoredState.completed, forKey: .state)
        }
    }
}
