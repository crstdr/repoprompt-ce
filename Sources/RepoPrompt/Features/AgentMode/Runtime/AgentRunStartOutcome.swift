import Foundation
import RepoPromptAIContracts

// MARK: - Provider control commands

/// Immutable identity carried to the final provider input seam. A pipeline start is not an
/// acknowledgment that the bytes reached the provider.
struct AgentSelfCompactionDispatchID: Equatable {
    enum Stage: Equatable {
        case compact
        case note
    }

    let requestID: UUID
    let stage: Stage
}

/// A provider-native maintenance command that RepoPrompt itself constructs, bound to the exact
/// provider conversation it was admitted for.
///
/// The provider-bound text is fixed here and never derived from caller input, so an overseer can ask
/// for a compaction without any sender-controlled string ever reaching a provider as a command. The
/// conversation binding travels with the command because run preparation can suspend after the
/// admitting transaction's last fence; the runtime re-proves it at its own send boundary.
struct AgentProviderControlCommand: Equatable {
    enum Kind: String, Equatable {
        case compact
    }

    let kind: Kind
    /// The exact app-session binding the command was admitted for. Every rebind — including one to
    /// the same session UUID — installs a new identity, so any rebind refuses the command.
    let expectedBinding: AgentPersistentSessionBindingIdentity
    /// The provider conversation the command was admitted for. It runs only against exactly this
    /// conversation; a fresh-start fallback or any other conversation refuses it.
    let expectedProviderConversation: String
    let selfCompactDispatchID: AgentSelfCompactionDispatchID?
    let claudeWakeCompaction: ClaudeWakeCompactionAdmission?
    let isClaudeOverflowRecovery: Bool

    static func compact(
        expectedBinding: AgentPersistentSessionBindingIdentity,
        expectedProviderConversation: String,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        claudeWakeCompaction: ClaudeWakeCompactionAdmission? = nil,
        isClaudeOverflowRecovery: Bool = false
    ) -> AgentProviderControlCommand {
        AgentProviderControlCommand(
            kind: .compact,
            expectedBinding: expectedBinding,
            expectedProviderConversation: expectedProviderConversation,
            selfCompactDispatchID: selfCompactDispatchID,
            claudeWakeCompaction: claudeWakeCompaction,
            isClaudeOverflowRecovery: isClaudeOverflowRecovery
        )
    }

    /// The exact provider-bound text: the native slash command and nothing else.
    var providerText: String {
        "/\(kind.rawValue)"
    }

    /// ACP runtimes whose advertised slash commands are the agent's own commands.
    ///
    /// OpenCode advertises the user's own commands and skills, so an advertised `compact` there may
    /// be a user command rather than native compaction; Cursor has no verified native command. Both
    /// stay unsupported whatever they advertise.
    static func acpRuntimeAdvertisesNativeCommands(_ agent: AgentProviderKind) -> Bool {
        switch agent {
        case .devin, .grokBuild, .antigravity:
            true
        case .openCode, .cursor, .codexExec, .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            false
        }
    }

    /// Whether `session`'s live ACP controller currently advertises `kind` in the provider session
    /// `providerConversation`. Live-unverified: no provider-recorded advertisement has been observed.
    @MainActor
    static func acpSession(
        _ session: AgentTabSession,
        advertises kind: Kind,
        inProviderConversation providerConversation: String
    ) -> Bool {
        guard acpRuntimeAdvertisesNativeCommands(session.selectedAgent),
              let controller = session.acpController
        else { return false }
        return controller.advertisesCommand(kind.rawValue, inProviderSession: providerConversation)
    }
}

// MARK: - Direct-start options

/// Narrow opt-outs for a run started by something other than the local composer.
///
/// Every field defaults to the ordinary local-send behaviour, so adding one cannot change an
/// existing caller. Only a caller that must not act as "the target's next local send" sets any of
/// them.
struct AgentDirectRunStartOptions: Equatable {
    /// Provider text approved by the composer is data, not a new slash invocation.
    var skipsSlashExpansion: Bool = false
    /// Leaves `pendingHandoff` completely untouched: not prepended, not marked staged, not cleared,
    /// and not consulted for the history/payload decision.
    ///
    /// A staged handoff belongs to whoever types the target's next message. A cross-session delivery
    /// must not spend it: doing so would splice the target's own forked transcript into a turn a
    /// different session initiated, and would leave the local user's next message without the
    /// continuity it was staged for.
    var ignoresPendingHandoff: Bool = false

    /// Marks this run as RepoPrompt's own lane-update follow-up rather than any kind of user send.
    ///
    /// A typed identity, deliberately **not** an empty-string check: "the caller passed no text" is a
    /// property a future refactor can produce by accident, whereas a wake ID can only come from the
    /// auto-wake coordinator. It carries no user-authored base instruction, appends no `.user` row,
    /// does not move `lastUserMessageAt`, and never consumes a staged handoff — the rendered lane
    /// claim the ordinary supplement path attaches is its whole new provider input.
    var laneUpdateWakeID: UUID?
    var periodicWakeID: UUID?

    /// Marks this run as a RepoPrompt-constructed provider maintenance command (an overseer
    /// compaction). Its provider input is exactly `command.providerText`: no user augmentation, no
    /// initial-thread context, no staged handoff, no oversight supplement, and no instruction or
    /// effort packaging, because any of those would turn a native command into inert prose.
    var providerControlCommand: AgentProviderControlCommand?

    /// One dedicated continuation-note turn; never an ordinary user send or a fallback queue item.
    var selfCompactDispatchID: AgentSelfCompactionDispatchID?

    /// Captured at producer scheduling time so a prior Stop cannot bless deferred work.
    var stopFence: AgentRunStartStopFence?
    var externalInputFence: AgentProviderLaunchInput.DispatchFence?
    /// Positive, exact retained-row candidate; absent for every non-composer producer.
    var localComposerCandidate: UUID?
    /// Exact row appended by this submission, never inferred from transcript history.
    /// Auto-wake and maintenance producers append no user row and leave this absent.
    var initialUserItemID: UUID?
    /// Original composer snapshot, separate from provider text containing prepared file bytes.
    var restorationDraftText: String?
    /// When true, the caller owns definitive-unsent rollback vs `.retained` settlement of
    /// `localComposerCandidate` using `dispatchObservation`, so `startup.start` does not
    /// blindly settle an untransferred start as `.retained`.
    var defersCandidateSettlementToCaller: Bool = false
    var computerUseAttempt: ComputerUseHelperAttempt?
    /// Set only from a trusted peer-attributed submission, never by parsing provider text.
    var isPeerMessage: Bool = false

    var skipsUserAugmentation: Bool {
        isPeerMessage || isLaneUpdate || periodicWakeID != nil || providerControlCommand != nil || selfCompactDispatchID != nil || computerUseAttempt != nil
    }

    var isLaneUpdate: Bool {
        laneUpdateWakeID != nil
    }

    static func periodicWake(
        wakeID: UUID,
        stopFence: AgentRunStartStopFence? = nil
    ) -> AgentDirectRunStartOptions {
        AgentDirectRunStartOptions(
            ignoresPendingHandoff: true,
            periodicWakeID: wakeID,
            stopFence: stopFence
        )
    }

    static let `default` = AgentDirectRunStartOptions()

    /// Options for `agent_session_link.send`.
    static let crossSessionDelivery = AgentDirectRunStartOptions(ignoresPendingHandoff: true)

    /// Options for one overseer-requested provider control command.
    static func providerControl(_ command: AgentProviderControlCommand) -> AgentDirectRunStartOptions {
        AgentDirectRunStartOptions(
            ignoresPendingHandoff: true,
            providerControlCommand: command,
            selfCompactDispatchID: command.selfCompactDispatchID,
            stopFence: command.claudeWakeCompaction?.stopFence
        )
    }

    static func selfCompactNote(requestID: UUID) -> AgentDirectRunStartOptions {
        AgentDirectRunStartOptions(
            ignoresPendingHandoff: true,
            selfCompactDispatchID: .init(requestID: requestID, stage: .note)
        )
    }

    /// Options for one automatic lane-update follow-up.
    static func laneUpdate(
        wakeID: UUID,
        stopFence: AgentRunStartStopFence? = nil
    ) -> AgentDirectRunStartOptions {
        AgentDirectRunStartOptions(
            ignoresPendingHandoff: true,
            laneUpdateWakeID: wakeID,
            stopFence: stopFence
        )
    }
}

// MARK: - Start outcome

/// An idle external submission observes the existing provider admission boundary, not
/// the earlier transfer of a task to the session. Every provider-owned producer settles it.
@MainActor
final class AgentRunDispatchObservation: Equatable {
    nonisolated static func == (lhs: AgentRunDispatchObservation, rhs: AgentRunDispatchObservation) -> Bool {
        lhs === rhs
    }

    enum Outcome: Equatable {
        case dispatched, queued, notAttempted, unconfirmed
    }

    private let sink = AgentSessionLinkManagedSteerSink()
    private let beforePhysicalWrite: (@MainActor () async -> Bool)?
    private let onCancelPreparedPhysicalWrite: (@MainActor () -> Void)?
    private let onBeginAttempt: (@MainActor () -> Void)?
    private let onConfirmNotAttempted: (@MainActor () -> Void)?
    private let onSettled: (@MainActor (Outcome) -> Void)?
    typealias PromotionDestination = @MainActor (AgentRunPendingInstruction) -> Void
    private var settlePromotion: (@MainActor (AgentRunStartStopFence?, PromotionDestination) -> Bool)?
    private var attempted = false
    private var settledOutcome: Outcome?

    private var settled: Bool {
        settledOutcome != nil
    }

    let promotedQueueID: UUID?

    var ownsPromotedTurn: Bool {
        promotedQueueID != nil
    }

    init(
        beforePhysicalWrite: (@MainActor () async -> Bool)? = nil,
        onCancelPreparedPhysicalWrite: (@MainActor () -> Void)? = nil,
        onBeginAttempt: (@MainActor () -> Void)? = nil,
        onConfirmNotAttempted: (@MainActor () -> Void)? = nil,
        onSettled: (@MainActor (Outcome) -> Void)? = nil,
        promotedQueueID: UUID? = nil,
        settlePromotion: (@MainActor (AgentRunStartStopFence?, PromotionDestination) -> Bool)? = nil
    ) {
        self.beforePhysicalWrite = beforePhysicalWrite
        self.onCancelPreparedPhysicalWrite = onCancelPreparedPhysicalWrite
        self.onBeginAttempt = onBeginAttempt
        self.onConfirmNotAttempted = onConfirmNotAttempted
        self.onSettled = onSettled
        self.settlePromotion = settlePromotion
        self.promotedQueueID = promotedQueueID
    }

    /// Optional async pre-write fence (e.g. durable retirement of persisted restart-recovery
    /// records before the physical provider write). Returns `false` if pre-write retirement fails
    /// so callers refuse before attempting any transport write.
    func preparePhysicalWrite() async -> Bool {
        guard !settled else { return false }
        guard let beforePhysicalWrite else { return true }
        let prepared = await beforePhysicalWrite()
        return prepared && !settled
    }

    /// Reverses pre-write retirement without settling this observation, so a healthy promoted
    /// sibling can be recomposed into a successor active batch without losing its live owner.
    /// Safe to invoke after `beginAttempt()` only when the transport proves zero bytes were written.
    func cancelPreparedPhysicalWrite() {
        guard !settled else { return }
        attempted = false
        onCancelPreparedPhysicalWrite?()
    }

    func beginAttempt() {
        guard !settled else { return }
        attempted = true
        onBeginAttempt?()
    }

    func confirmDispatch() {
        guard !settled else { return }
        settledOutcome = .dispatched
        onSettled?(.dispatched)
        sink.resolve(.delivered(.runStarted))
    }

    /// Use only when the transport guarantees that this input did not reach its write boundary.
    func confirmNotAttempted() {
        guard !settled else { return }
        settledOutcome = .notAttempted
        attempted = false
        onConfirmNotAttempted?()
        onSettled?(.notAttempted)
        sink.resolve(.notAccepted(message: "Initial provider dispatch was not attempted."))
    }

    func finish() {
        guard !settled else { return }
        if attempted {
            settledOutcome = .unconfirmed
            onSettled?(.unconfirmed)
            sink.resolve(.unconfirmed(message: "Initial provider dispatch was not confirmed."))
        } else {
            confirmNotAttempted()
        }
    }

    /// A producer with definitive non-delivery proof may return a promoted input to a
    /// deferred queue or to the composer, even if the transport already settled its receipt.
    @discardableResult
    func settleUnattemptedPromotion(
        stopFence: AgentRunStartStopFence? = nil,
        destination: @escaping PromotionDestination
    ) -> Bool {
        guard let settlePromotion else { return false }
        self.settlePromotion = nil
        confirmNotAttempted()
        guard settledOutcome == .notAttempted else { return false }
        return settlePromotion(stopFence, destination)
    }

    func outcome() async -> Outcome {
        switch await sink.awaitOutcome(timeoutSeconds: nil) {
        case .delivered: .dispatched
        case .unconfirmed: .unconfirmed
        case .notAccepted: .notAttempted
        }
    }
}

/// Provider-neutral record of whether a run reached its provider pipeline.
///
/// `AgentModeRunComposition.startRun` returns `CodexAgentModeCoordinator.NativeSendOutcome?`, where
/// `nil` means "not a Codex native send" — it says nothing about success, so Claude, ACP, and
/// headless report success and pre-start failure identically. Callers that must distinguish the two
/// (currently only the cross-session send receipt) pass a recorder instead of changing that return
/// type, which would touch every existing caller.
///
/// Defaults to `.startFailed` on purpose: a path that returns without recording is a path nobody
/// proved started, and a receipt that says `run_start_failed` makes the observer poll, whereas a
/// wrong `run_started` makes it wait for output that will never arrive.
@MainActor
final class AgentRunStartOutcomeRecorder {
    enum Outcome: Equatable {
        /// The run reached its provider pipeline. Later provider failures are ordinary run failures.
        case accepted
        /// The run was rejected before provider startup. No provider turn exists.
        case startFailed(message: String?)

        var didStart: Bool {
            self == .accepted
        }
    }

    /// Only the Claude proactive maintenance pipeline sets these. Start acceptance alone is not
    /// evidence of a successful compact, and another run's task must never resume the parked wake.
    var claudeWakeCompactionTask: Task<Void, Never>?
    var claudeWakeCompactionVerified = false

    var dispatchObservation: AgentRunDispatchObservation?
    var deferredTurnHandledByLauncher = false
    var deferredTurnRestorationEntry: AgentSessionQueuedComposerRuntime.RestorableEntry?
    /// Explicit replayable user-intent provenance for an initial ACP turn started via
    /// cross-session send or a typed managed rollover, so later consecutive steering preserves
    /// per-segment managed liveness witnesses if interrupted.
    var acpInitialProvenance: [AgentACPSteeringAttemptLedger.ReplayableUserIntent]?

    private(set) var hasRecordedOutcome = false
    private(set) var outcome: Outcome = .startFailed(message: nil) {
        didSet { hasRecordedOutcome = true }
    }

    /// Kept with the originating launch, not inferred from a terminal error or transcript row.
    var recoverUnwrittenProviderSwitch: (@MainActor (AgentSessionLinkPromptDispatchID) async -> Void)?
    var recoverRejectedCodexStart: (@MainActor (AgentRunOwnership, String) async -> Void)?

    init() {}

    func recordAccepted() {
        outcome = .accepted
    }

    func recordStartFailure(message: String?) {
        outcome = .startFailed(message: message)
    }

    /// Maps the Codex native send outcome onto the provider-neutral vocabulary. A durably queued
    /// fallback counts as started: the message is committed to the provider pipeline.
    func record(codexOutcome: CodexAgentModeCoordinator.NativeSendOutcome) {
        switch codexOutcome {
        case .sent, .queuedFallback:
            recordAccepted()
        case let .preDispatchRejected(message), let .failed(message):
            recordStartFailure(message: message)
        case let .stale(reason):
            recordStartFailure(message: reason)
        case .cancelled:
            recordStartFailure(message: nil)
        }
    }
}
