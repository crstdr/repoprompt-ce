import Foundation
import RepoPromptACPProviders

/// In-memory, attempt-scoped owner for ACP active steering readiness, single in-flight batch
/// reservation, exact terminal cut, and bounded logical predecessor provenance.
///
/// Installed synchronously on `AgentTabSession` before `.running` is published. Never persisted,
/// never mirrors controller terminal state, and never owns queue or claim storage.
@MainActor
final class AgentACPSteeringAttemptLedger {
    enum Phase: Equatable {
        case starting
        case ready
        case closed(reason: String)
    }

    /// Replayable provider-facing user intent captured from an actually dispatched producer
    /// (never inferred from transcript order and never containing system/oversight supplements).
    struct ReplayableUserIntent: Equatable {
        let sourceID: UUID
        let providerText: String
        let managed: AgentTabSession.ACPSteeringManagedContext?
        let runtimeInputAdmission: AgentSessionProviderInputRuntime.Admission?

        init(
            sourceID: UUID,
            providerText: String,
            managed: AgentTabSession.ACPSteeringManagedContext? = nil,
            runtimeInputAdmission: AgentSessionProviderInputRuntime.Admission? = nil
        ) {
            self.sourceID = sourceID
            self.providerText = providerText
            self.managed = managed
            self.runtimeInputAdmission = runtimeInputAdmission
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.sourceID == rhs.sourceID && lhs.providerText == rhs.providerText
        }
    }

    enum PredecessorProvenance: Equatable {
        case none
        case confirmed([ReplayableUserIntent])
        case unknown
    }

    struct InFlightBatch {
        let batchID: UUID
        let entries: [AgentTabSession.ACPSteeringInstruction]
        let userInputTokens: [Int]
        let writeReceipt: ACPAgentSessionController.PromptWriteReceipt
        var replacementToken: ACPAgentSessionController.SteeringReplacementToken?
        var wasActuallyCancelled: Bool = false
    }

    let ownership: AgentRunOwnership
    private(set) var runID: UUID?
    private(set) weak var controller: ACPAgentSessionController?
    private(set) var phase: Phase
    private(set) var consumerReady: Bool
    private(set) var initialPromptWritten: Bool
    private(set) var inFlight: InFlightBatch?
    private var claimedBatchIDs: Set<UUID> = []
    private(set) var predecessorProvenance: PredecessorProvenance
    /// Set when an active predecessor was actually cancelled via `session/cancel` and its
    /// replacement has not yet been written, so the first healthy fallback may carry A's
    /// confirmed provenance at most once.
    private(set) var hasUnreplacedActualCancel: Bool = false

    /// One-shot callback fired when `.starting` transitions to `.ready` (both consumer installed
    /// and initial prompt A written to wire).
    var onReady: (@MainActor () -> Void)?

    init(
        ownership: AgentRunOwnership,
        initiallyReady: Bool = false,
        runID: UUID? = nil,
        controller: ACPAgentSessionController? = nil,
        initialProvenance: [ReplayableUserIntent] = []
    ) {
        self.ownership = ownership
        self.runID = runID
        self.controller = controller
        if initiallyReady {
            phase = .ready
            consumerReady = true
            initialPromptWritten = true
        } else {
            phase = .starting
            consumerReady = false
            initialPromptWritten = false
        }
        predecessorProvenance = initialProvenance.isEmpty ? .none : .confirmed(initialProvenance)
    }

    var isReady: Bool {
        phase == .ready
    }

    var isClosed: Bool {
        if case .closed = phase { return true }
        return false
    }

    func matches(
        ownership: AgentRunOwnership,
        runID: UUID,
        controller: ACPAgentSessionController
    ) -> Bool {
        self.ownership == ownership
            && self.runID == runID
            && self.controller === controller
    }

    func bind(runID: UUID, controller: ACPAgentSessionController) {
        guard !isClosed else { return }
        self.runID = runID
        self.controller = controller
    }

    func markConsumerReady() {
        guard phase == .starting else { return }
        consumerReady = true
        promoteToReadyIfPossible()
    }

    func noteInitialPromptWritten(provenance: [ReplayableUserIntent]) {
        guard !isClosed else { return }
        initialPromptWritten = true
        predecessorProvenance = provenance.isEmpty ? .none : .confirmed(provenance)
        hasUnreplacedActualCancel = false
        if phase == .starting {
            promoteToReadyIfPossible()
        }
    }

    private func promoteToReadyIfPossible() {
        guard phase == .starting, consumerReady, initialPromptWritten else { return }
        phase = .ready
        let callback = onReady
        onReady = nil
        callback?()
    }

    @discardableResult
    func reserveBatch(
        batchID: UUID,
        entries: [AgentTabSession.ACPSteeringInstruction],
        userInputTokens: [Int],
        writeReceipt: ACPAgentSessionController.PromptWriteReceipt
    ) -> InFlightBatch? {
        guard phase == .ready, inFlight == nil, !entries.isEmpty else { return nil }
        let batch = InFlightBatch(
            batchID: batchID,
            entries: entries,
            userInputTokens: userInputTokens,
            writeReceipt: writeReceipt
        )
        inFlight = batch
        return batch
    }

    func canWrite(batchID: UUID) -> Bool {
        phase == .ready && inFlight?.batchID == batchID
    }

    func recordActualCancel(
        batchID: UUID,
        token: ACPAgentSessionController.SteeringReplacementToken
    ) {
        guard var batch = inFlight, batch.batchID == batchID else { return }
        batch.replacementToken = token
        batch.wasActuallyCancelled = true
        inFlight = batch
        hasUnreplacedActualCancel = true
    }

    func recordConfirmedWrite(batchID: UUID, messages: [ReplayableUserIntent]) {
        guard inFlight?.batchID == batchID else { return }
        predecessorProvenance = messages.isEmpty ? .none : .confirmed(messages)
        hasUnreplacedActualCancel = false
    }

    func recordUncertainWrite(batchID: UUID) {
        if inFlight?.batchID == batchID {
            inFlight = nil
        }
        predecessorProvenance = .unknown
        hasUnreplacedActualCancel = false
    }

    func releaseInFlight(batchID: UUID) {
        guard inFlight?.batchID == batchID else { return }
        inFlight = nil
    }

    func wasClaimedForRecovery(batchID: UUID) -> Bool {
        claimedBatchIDs.contains(batchID)
    }

    func takeUnwrittenForTerminal(
        ownership: AgentRunOwnership
    ) -> (entries: [AgentTabSession.ACPSteeringInstruction], tokens: [Int])? {
        guard self.ownership == ownership, let batch = inFlight else { return nil }
        guard batch.writeReceipt.tryRevokeBeforeWrite() else {
            // Controller already claimed physical write admission (or wrote); this batch
            // retains its own receipt owner and cannot be reclaimed as unwritten.
            return nil
        }
        inFlight = nil
        claimedBatchIDs.insert(batch.batchID)
        return (batch.entries, batch.userInputTokens)
    }

    /// Closes the ledger on synchronous session disposal / ephemeral teardown and revokes any
    /// un-admitted in-flight write receipt without marking local drafts as claimed, so a
    /// cancelled flush task still restores local drafts if needed.
    func closeWithoutClaimingLocalDrafts(reason: String) {
        onReady = nil
        _ = inFlight?.writeReceipt.tryRevokeBeforeWrite()
        if !isClosed {
            phase = .closed(reason: reason)
        }
    }

    /// Returns eligible confirmed predecessor intents excluding `excludedSourceIDs` and any
    /// managed predecessor whose authority/liveness fence is no longer current.
    func interruptedMessages(
        excluding excludedSourceIDs: Set<UUID>,
        isManagedCurrent: (AgentTabSession.ACPSteeringManagedContext, AgentSessionProviderInputRuntime.Admission?) -> Bool
    ) -> [ReplayableUserIntent] {
        guard case let .confirmed(intents) = predecessorProvenance else { return [] }
        return intents.filter { intent in
            guard !excludedSourceIDs.contains(intent.sourceID) else { return false }
            guard !intent.providerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            if let managed = intent.managed {
                return isManagedCurrent(managed, intent.runtimeInputAdmission)
            }
            return true
        }
    }

    func consumeUnreplacedActualCancel() -> Bool {
        let wasCancelled = hasUnreplacedActualCancel
        hasUnreplacedActualCancel = false
        return wasCancelled
    }

    @discardableResult
    func close(
        ownership: AgentRunOwnership,
        reason: String
    ) -> (entries: [AgentTabSession.ACPSteeringInstruction], tokens: [Int])? {
        guard self.ownership == ownership else { return nil }
        onReady = nil
        let unwritten = takeUnwrittenForTerminal(ownership: ownership)
        if !isClosed {
            phase = .closed(reason: reason)
        }
        return unwritten
    }
}
