import Foundation
import os
import RepoPromptCodexProvider

/// Single storage owner for a session's Codex turn routing and fallback work.
/// The session retains this owner across coordinator calls and controller replacement;
/// it is not a second session registry, run lifecycle, or durable store. Existing
/// coordinator paths still decide when to reset, cancel, drain, or restore drafts.
///
/// MainActor isolation matches the existing coordinator/session mutation order. No
/// task is launched here and no provider, view model, or presentation is retained.
@MainActor
final class CodexTurnRuntimeState {
    struct CarrierStart: Equatable {
        let submissionID: UUID
        let context: AgentSessionLinkDispatchContext
        let controllerID: ObjectIdentifier
        let runID: UUID
        let runAttemptID: UUID?
        let binding: AgentSessionRestorationBindingToken?
        var acceptedTurnID: String?
        var deferredAuthFailures: [String?: DeferredAuthFailure] = [:]
    }

    struct DeferredAuthFailure: Equatable {
        let message: String
        let issue: CodexNativeSessionController.ServerRequestIssue?
    }

    struct PendingAuthRetryTurn: Equatable {
        let submissionID = UUID()
        /// Undecorated provider text, exactly as every other Codex buffer stores it.
        var text: String
        var attachments: [AgentFileAttachment]
        var model: String?
        var reasoningEffort: String?
        var serviceTier: String?
        var attachmentReservationID: UUID?
        var expectedTurnID: String?
        var auditTurnID: UUID?
        var autoEffortApplied = false
        var retryAttempted: Bool = false
        /// Final monitoring identity composed for the original physical dispatch, if any.
        var monitoringDispatchID: AgentSessionLinkPromptDispatchID?
        var monitoringDispatchContext: AgentSessionLinkDispatchContext?
        /// Accepted oversight claim from the original dispatch, retained so managed-auth replay can
        /// attach the byte-equivalent supplement without acknowledging it twice.
        var monitoringClaim: AgentSessionLinkOutboundPromptClaim?
        var externalInputFence: AgentProviderLaunchInput.DispatchFence?
    }

    enum TurnKind: String {
        case user
        case compact
        case review
        case unknown
    }

    struct HookGateBindingIdentity: Equatable {
        let controllerInstanceID: ObjectIdentifier
        let controllerGeneration: UUID
    }

    struct AuthoritativeTurnIdentity: Equatable {
        let threadID: String
        let turnID: String
        let turnKind: TurnKind
        let controllerInstanceID: ObjectIdentifier
        let controllerGeneration: UUID
        let runID: UUID?
        let runAttemptID: UUID
    }

    struct AnonymousTurnLiveness: Equatable {
        let threadID: String
        let turnKind: TurnKind
        let controllerInstanceID: ObjectIdentifier
        let controllerGeneration: UUID
        let runID: UUID?
        let runAttemptID: UUID
    }

    enum FallbackOrigin: Equatable {
        case manual
        case mcp(attemptID: UUID)

        var isMCP: Bool {
            switch self {
            case .mcp:
                true
            case .manual:
                false
            }
        }
    }

    @MainActor
    final class DispatchSerialGate {
        private var nextTicket: UInt64 = 0
        private var servingTicket: UInt64 = 0
        private var cancelledTickets: Set<UInt64> = []
        private var waiters: [UInt64: CheckedContinuation<Bool, Never>] = [:]

        func issueTicket() -> UInt64 {
            defer { nextTicket &+= 1 }
            return nextTicket
        }

        func awaitTurn(_ ticket: UInt64) async -> Bool {
            if cancelledTickets.remove(ticket) != nil {
                advancePastCancelledTickets()
                return false
            }
            if ticket == servingTicket {
                return true
            }
            return await withCheckedContinuation { continuation in
                waiters[ticket] = continuation
            }
        }

        func isServing(_ ticket: UInt64) -> Bool {
            ticket == servingTicket && ticket != nextTicket
        }

        func finish(_ ticket: UInt64) {
            guard ticket == servingTicket else { return }
            servingTicket &+= 1
            advancePastCancelledTickets()
            waiters.removeValue(forKey: servingTicket)?.resume(returning: true)
        }

        func cancel(_ ticket: UInt64) {
            if let waiter = waiters.removeValue(forKey: ticket) {
                waiter.resume(returning: false)
            }
            cancelledTickets.insert(ticket)
            guard ticket == servingTicket else { return }
            advancePastCancelledTickets()
            waiters.removeValue(forKey: servingTicket)?.resume(returning: true)
        }

        private func advancePastCancelledTickets() {
            while cancelledTickets.remove(servingTicket) != nil {
                servingTicket &+= 1
            }
        }
    }

    enum FallbackReason: Equatable {
        case userQueued
        case activeWithoutAuthoritativeIdentity
        case staleAuthoritativeIdentity
        case nonSteerableTurn(kind: TurnKind)
        case noActiveTurn(failure: CodexAppServerClient.RequestFailure)
        case expectedTurnMismatch(
            expectedTurnID: String,
            actualTurnID: String?,
            failure: CodexAppServerClient.RequestFailure
        )
        case activeTurnNotSteerable(
            turnKind: String?,
            failure: CodexAppServerClient.RequestFailure
        )
    }

    struct FallbackSubmissionContext: Equatable {
        let queueID: UUID
        let providerText: String
        let attachments: [AgentFileAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        let draftText: String
        let optimisticUserItemID: UUID?
        let origin: FallbackOrigin
        let dispatchTicket: UInt64?
        var stopFence: AgentRunStartStopFence?
        /// Explicit composer provenance; absent/internal contexts never inherit companion access.
        var isLocalUserInput: Bool = false
        var externalInputFence: AgentProviderLaunchInput.DispatchFence?
        var manualPublication: AgentSessionTranscriptRefreshRuntime.ManualPublication?
    }

    struct FallbackBlockingTurn: Equatable {
        let threadID: String
        let turnID: String
        let controllerInstanceID: ObjectIdentifier
        let controllerGeneration: UUID
        let runID: UUID?
        let runAttemptID: UUID
    }

    struct PendingSteerLifecycleReconciliation: Equatable {
        let priorIdentity: AuthoritativeTurnIdentity
        let acceptedDispatchTurnID: String
    }

    enum FallbackQueueState: Equatable {
        case queued
        case eligibleForSuccessor(completedTurnID: String)
        case dispatching
        case awaitingLifecycleStart
        case lifecycleStarted
    }

    enum FallbackEntryPayload: Equatable {
        case materialized(optimisticUserItemID: UUID?, manualPublication: AgentSessionTranscriptRefreshRuntime.ManualPublication? = nil)
        case deferredLocalComposer(AgentQueuedComposerTurn, materializedUserItemID: UUID?)
    }

    enum HookAdmission: Equatable {
        case owner(UUID)
        case completion(UUID)
        case selected(UUID)
    }

    struct FallbackQueueEntry: Equatable, Identifiable {
        let id: UUID
        let hookAdmission: HookAdmission?
        let providerText: String
        let attachments: [AgentFileAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        let model: String?
        let reasoningEffort: String?
        let serviceTier: String?
        var autoEffortApplied = false
        let attachmentReservationID: UUID?
        var payload: FallbackEntryPayload
        let draftText: String
        let origin: FallbackOrigin
        let fallbackReason: FallbackReason
        let originThreadID: String
        let originControllerInstanceID: ObjectIdentifier
        let originControllerGeneration: UUID
        let originRunID: UUID
        let originRunAttemptID: UUID
        var blockingTurn: FallbackBlockingTurn?
        var state: FallbackQueueState
        var monitoringDispatchContext: AgentSessionLinkDispatchContext?
        var stopFence: AgentRunStartStopFence?
        var externalInputFence: AgentProviderLaunchInput.DispatchFence?
        var writeAttempted = false

        /// Live user-item identity for both pre-materialized entries and deferred entries once materialized.
        var optimisticUserItemID: UUID? {
            switch payload {
            case let .materialized(optimisticUserItemID, _):
                optimisticUserItemID
            case let .deferredLocalComposer(_, materializedUserItemID):
                materializedUserItemID
            }
        }

        var deferredComposerTurn: AgentQueuedComposerTurn? {
            switch payload {
            case .materialized:
                nil
            case let .deferredLocalComposer(turn, _):
                turn
            }
        }

        mutating func setMaterializedUserItemID(_ itemID: UUID?) {
            switch payload {
            case let .materialized(originalID, _):
                if originalID != itemID { payload = .materialized(optimisticUserItemID: itemID) }
            case let .deferredLocalComposer(turn, _):
                payload = .deferredLocalComposer(turn, materializedUserItemID: itemID)
            }
        }

        init(
            id: UUID,
            providerText: String,
            attachments: [AgentFileAttachment],
            taggedFileAttachments: [AgentTaggedFileAttachment],
            model: String?,
            reasoningEffort: String?,
            serviceTier: String?,
            autoEffortApplied: Bool = false,
            attachmentReservationID: UUID?,
            optimisticUserItemID: UUID?,
            draftText: String,
            origin: FallbackOrigin,
            fallbackReason: FallbackReason,
            originThreadID: String,
            originControllerInstanceID: ObjectIdentifier,
            originControllerGeneration: UUID,
            originRunID: UUID,
            originRunAttemptID: UUID,
            blockingTurn: FallbackBlockingTurn?,
            state: FallbackQueueState,
            monitoringDispatchContext: AgentSessionLinkDispatchContext? = nil,
            stopFence: AgentRunStartStopFence? = nil,
            externalInputFence: AgentProviderLaunchInput.DispatchFence? = nil,
            hookAdmission: HookAdmission? = nil,
            payload: FallbackEntryPayload? = nil
        ) {
            self.id = id
            self.hookAdmission = hookAdmission
            self.providerText = providerText
            self.attachments = attachments
            self.taggedFileAttachments = taggedFileAttachments
            self.model = model
            self.reasoningEffort = reasoningEffort
            self.serviceTier = serviceTier
            self.autoEffortApplied = autoEffortApplied
            self.attachmentReservationID = attachmentReservationID
            self.payload = payload ?? .materialized(optimisticUserItemID: optimisticUserItemID)
            self.draftText = draftText
            self.origin = origin
            self.fallbackReason = fallbackReason
            self.originThreadID = originThreadID
            self.originControllerInstanceID = originControllerInstanceID
            self.originControllerGeneration = originControllerGeneration
            self.originRunID = originRunID
            self.originRunAttemptID = originRunAttemptID
            self.blockingTurn = blockingTurn
            self.state = state
            self.monitoringDispatchContext = monitoringDispatchContext
            self.stopFence = stopFence
            self.externalInputFence = externalInputFence
        }
    }

    var pendingTurnKind: TurnKind?
    var authSubmissionID: UUID?
    var carrierStart: CarrierStart?
    var pendingAuthRetryTurn: PendingAuthRetryTurn? {
        didSet {
            if let id = pendingAuthRetryTurn?.submissionID, id != authSubmissionID {
                authSubmissionID = id
                carrierStart = nil
            }
        }
    }

    var authoritativeActiveTurn: AuthoritativeTurnIdentity?
    var anonymousActiveTurn: AnonymousTurnLiveness?
    var routingObservedTurnID: String?
    var pendingSteerLifecycleReconciliation: PendingSteerLifecycleReconciliation?
    /// The event owns this until settlement. A pre-publication retry carries the
    /// same selection, never a newly observed queue. The session holds it weakly.
    @MainActor
    final class CompletionGate {
        let token: UUID
        let owner: AgentRunOwnership
        let blocker: FallbackBlockingTurn
        let generation: UInt64
        let origin: AgentTabSession.CodexHookGateOrigin
        let waiterID = UUID()
        // Cancellation can precede removal of the waiter on the main actor.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        fileprivate(set) var intact = true
        // Only explicit user cancellations may explain an empty dependency.
        // Promotion or route withdrawal transfers work elsewhere, not to T1.
        fileprivate var cancellationsOnly = true
        fileprivate(set) var cancelledLastAdmission = false
        private(set) var ownsTerminal = false
        /// The owner clears its token before the listener resumes. Token absence
        /// alone cannot distinguish a real release from cancellation or reset.
        var ownerReleased = false
        // No selection can also mean that the listener already decided against a successor.
        var bindingClosed = false
        fileprivate(set) var selection: CodexAgentModeCoordinator.FallbackPublication?

        func invalidateCancellation() {
            cancellationsOnly = false
            cancelledLastAdmission = false
        }

        init(token: UUID, owner: AgentRunOwnership, blocker: FallbackBlockingTurn, generation: UInt64, origin: AgentTabSession.CodexHookGateOrigin) {
            self.token = token
            self.owner = owner
            self.blocker = blocker
            self.generation = generation
            self.origin = origin
        }

        func receiveTerminalOwnership() -> Bool {
            guard !ownsTerminal, !cancelled.withLock({ $0 }) else { return false }
            ownsTerminal = true
            return true
        }
    }

    weak var completionGate: CompletionGate?
    private var queuedEntries: [FallbackQueueEntry] = [] {
        didSet { onMonitorObservationInputsChanged?() }
    }

    var fallbackQueue: [FallbackQueueEntry] {
        get { queuedEntries }
        set {
            invalidateCompletion()
            queuedEntries = newValue
        }
    }

    func hookAdmission(owner: UUID?) -> HookAdmission? {
        guard let owner else { return nil }
        return completionGate?.token == owner ? .completion(owner) : .owner(owner)
    }

    /// Eligibility is the only permitted change to the head while the gate is open.
    func selectFallback(_ head: FallbackQueueEntry) {
        queuedEntries[0] = head
    }

    func trackSelection(_ publication: CodexAgentModeCoordinator.FallbackPublication, gate: CompletionGate) {
        guard completionGate === gate, gate.intact, queuedEntries.first == publication.head else { return }
        gate.selection = publication
    }

    /// Seal the last proven cohort once, before ownership ends or an unrelated
    /// mutation replaces it. Sharing Array storage avoids copying on every admission.
    func freezeSelection(_ gate: CompletionGate) {
        guard completionGate === gate, let selection = gate.selection else { return }
        gate.selection = nil
        if gate.intact, queuedEntries.first == selection.head {
            selection.freezeQueue(queuedEntries)
        }
    }

    private func invalidateCompletion() {
        guard let gate = completionGate else { return }
        freezeSelection(gate)
        gate.intact = false
        gate.invalidateCancellation()
    }

    func admitFallback(_ entry: FallbackQueueEntry) {
        if let gate = completionGate, gate.selection != nil, entry.hookAdmission != .selected(gate.token) {
            invalidateCompletion()
        }
        completionGate?.cancelledLastAdmission = false
        queuedEntries.append(entry)
    }

    func withdrawQueuedFallback(at index: Int, userCancellation: CompletionGate? = nil) {
        if let gate = completionGate {
            if userCancellation !== gate { gate.cancellationsOnly = false }
            gate.cancelledLastAdmission = gate.intact && gate.cancellationsOnly && queuedEntries.count == 1
        }
        queuedEntries.remove(at: index)
    }

    func retargetFallbacks(from old: FallbackBlockingTurn?, to new: FallbackBlockingTurn?) {
        func retarget(_ entries: inout [FallbackQueueEntry]) {
            for index in entries.indices where entries[index].state == .queued && entries[index].blockingTurn == old {
                entries[index].blockingTurn = new
            }
        }
        guard queuedEntries.contains(where: { $0.state == .queued && $0.blockingTurn == old }) else { return }
        invalidateCompletion()
        retarget(&queuedEntries)
    }

    /// The gate has released. Bind only the suffix admitted during this exact wait.
    func bindCompletionArrivals(_ gate: CompletionGate, to blocker: FallbackBlockingTurn, permits: (FallbackQueueEntry) -> Bool) -> Bool {
        guard completionGate === gate, gate.intact else { return false }
        var start = queuedEntries.endIndex
        while start > 0, queuedEntries[start - 1].hookAdmission == .completion(gate.token) {
            guard permits(queuedEntries[start - 1]) else { return false }
            start -= 1
        }
        if start < queuedEntries.endIndex {
            func bind(_ entries: inout [FallbackQueueEntry]) {
                for index in start ..< entries.endIndex {
                    entries[index].blockingTurn = blocker
                }
            }
            bind(&queuedEntries)
        }
        return gate.intact
    }

    var fallbackDispatchInFlight: FallbackQueueEntry? {
        didSet { onMonitorObservationInputsChanged?() }
    }

    /// Bridges queued follow-ups to a hook-gate owner's turn for as long as that turn has no
    /// settled identity of its own. Whichever of the accepted `turn/start` receipt or the
    /// lifecycle start arrives first supplies the value — they race, and the queue has to be
    /// bound by then either way. It is transient by design: the turn's terminal event either
    /// upgrades it to the identity-derived blocker or resolves the queue outright.
    var fallbackHookGateOwnerBlocker: FallbackBlockingTurn?
    var fallbackPumpTask: Task<Void, Never>? {
        didSet { onMonitorObservationInputsChanged?() }
    }

    var fallbackSuccessorRetryTask: Task<Void, Never>?
    /// The suspended failure frame owns this receipt. A synchronous reset can
    /// consume it, but this session never retains the frame or its captured queue.
    weak var finalizingFallbackFailure: CodexAgentModeCoordinator.FinalizingFallbackFailure?
    let dispatchSerialGate = DispatchSerialGate()

    /// Weakly bridged by the session to its existing oversight observation channel.
    /// Fires with the same write semantics as the retired session stored properties.
    var onMonitorObservationInputsChanged: (() -> Void)?
}
