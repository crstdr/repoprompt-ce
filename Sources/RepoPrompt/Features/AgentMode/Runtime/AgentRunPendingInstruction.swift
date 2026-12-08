import Foundation
import RepoPromptDomainRuntime

/// Snapshot of a user-authored composer message queued for turn-boundary delivery.
/// No `.user` transcript row exists until the queued item is actually materialized at dispatch.
struct AgentQueuedComposerTurn: Equatable {
    let rawDraftText: String
    let displayText: String
    let composedBaseText: String
    let taggedFileAttachments: [AgentTaggedFileAttachment]
    /// Explicitly selected composer workflow (never a display-only slash skill pill).
    let selectedWorkflow: AgentWorkflowDefinition?
    /// Transcript bubble display workflow (`selectedWorkflow` or display-only slash skill metadata).
    let bubbleWorkflow: AgentWorkflowDefinition?
    let workflowMutationGeneration: UInt64?
    let repromptedText: String?
    let repromptAudit: AgentAutomationTurnAudit.Reprompt?
    let skipsSlashExpansion: Bool

    init(
        rawDraftText: String,
        displayText: String,
        composedBaseText: String,
        taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        selectedWorkflow: AgentWorkflowDefinition? = nil,
        bubbleWorkflow: AgentWorkflowDefinition? = nil,
        workflowMutationGeneration: UInt64? = nil,
        repromptedText: String? = nil,
        repromptAudit: AgentAutomationTurnAudit.Reprompt? = nil,
        skipsSlashExpansion: Bool = false
    ) {
        self.rawDraftText = rawDraftText
        self.displayText = displayText
        self.composedBaseText = composedBaseText
        self.taggedFileAttachments = taggedFileAttachments
        self.selectedWorkflow = selectedWorkflow
        self.bubbleWorkflow = bubbleWorkflow ?? selectedWorkflow
        self.workflowMutationGeneration = workflowMutationGeneration
        self.repromptedText = repromptedText
        self.repromptAudit = repromptAudit
        self.skipsSlashExpansion = skipsSlashExpansion
    }

    func persistedRecoveryRepresentation(id: UUID) -> AgentPersistedQueuedComposerTurn {
        AgentPersistedQueuedComposerTurn(
            id: id,
            rawDraftText: repromptedText ?? rawDraftText,
            taggedFileAttachments: taggedFileAttachments,
            workflowID: selectedWorkflow?.id
        )
    }
}

/// Additive, restart-safe recovery metadata for unexecuted queued composer turns.
/// Never auto-executed on restore; recovered into editable composer draft state instead.
struct AgentPersistedQueuedComposerTurn: Codable, Equatable, Identifiable {
    let id: UUID
    let rawDraftText: String
    let taggedFileAttachments: [AgentTaggedFileAttachment]
    let workflowID: String?

    init(
        id: UUID,
        rawDraftText: String,
        taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        workflowID: String? = nil
    ) {
        self.id = id
        self.rawDraftText = rawDraftText
        self.taggedFileAttachments = taggedFileAttachments
        self.workflowID = workflowID
    }
}

/// A provider follow-up and its separately typed, locally restorable payload.
/// Exhaustive payload cases force every consumer to distinguish pre-materialized follow-ups
/// from deferred local-composer queue items that have no `.user` row yet.
struct AgentRunPendingInstruction: Equatable, Identifiable, ExpressibleByStringLiteral {
    enum Payload: Equatable {
        case materialized(providerText: String, localDraftText: String?, skipsSlashExpansion: Bool)
        case deferredLocalComposer(AgentQueuedComposerTurn)
    }

    let id: UUID
    let payload: Payload
    /// A zero-write ACP steering conversion can include interrupted provider input without
    /// changing the original composer snapshot used for recovery.
    struct PreparedProviderInput: Equatable {
        let text: String
        let skipsSlashExpansion: Bool
        /// The vacated optimistic user row's sequence key, retained only in memory.
        let originalUserSequenceIndex: Int?
    }

    /// Transient in-memory ACP rollover context retained across completed-run continuation
    /// handoffs. Stores decomposable per-producer segments in FIFO order so revoking one
    /// managed entry withdraws only that producer while preserving healthy siblings.
    /// Never persisted; evaluated for exact authority revalidation and failure/Stop
    /// withdrawal without widening permissions or re-invoking `commitAuthorization`.
    struct ACPManagedFollowUpContext {
        struct Segment {
            let id: UUID
            let sourceID: UUID
            let providerText: String
            let draftText: String
            let optimisticUserItemID: UUID?
            let managed: AgentTabSession.ACPSteeringManagedContext?
            let runtimeInputAdmission: AgentSessionProviderInputRuntime.Admission?
        }

        let segments: [Segment]
        let interruptedProviderTexts: [String]
        let cancelFirst: Bool

        var managedEntries: [AgentTabSession.ACPSteeringManagedContext] {
            segments.compactMap(\.managed)
        }
    }

    let deferredProviderInput: PreparedProviderInput?
    /// Existing request rows represented by a converted ACP steering batch.
    let materializedUserItemIDs: [UUID]
    /// Retains the producer's original Stop generation across terminal follow-up handoffs.
    let stopFence: AgentRunStartStopFence?
    /// Transient in-memory ACP managed authority/provenance context for typed rollover.
    let acpManagedContext: ACPManagedFollowUpContext?

    var providerText: String {
        switch payload {
        case let .materialized(providerText, _, _):
            providerText
        case let .deferredLocalComposer(turn):
            deferredProviderInput?.text ?? turn.composedBaseText
        }
    }

    var localDraftText: String? {
        switch payload {
        case let .materialized(_, localDraftText, _):
            localDraftText
        case let .deferredLocalComposer(turn):
            turn.repromptedText ?? turn.rawDraftText
        }
    }

    var skipsSlashExpansion: Bool {
        switch payload {
        case let .materialized(_, _, skipsSlashExpansion):
            skipsSlashExpansion
        case let .deferredLocalComposer(turn):
            deferredProviderInput?.skipsSlashExpansion ?? turn.skipsSlashExpansion
        }
    }

    var deferredComposerTurn: AgentQueuedComposerTurn? {
        switch payload {
        case .materialized:
            nil
        case let .deferredLocalComposer(turn):
            turn
        }
    }

    var isDeferredLocalComposer: Bool {
        deferredComposerTurn != nil
    }

    var providerTaggedFileAttachments: [AgentTaggedFileAttachment] {
        deferredProviderInput == nil ? (deferredComposerTurn?.taggedFileAttachments ?? []) : []
    }

    init(
        id: UUID = UUID(),
        payload: Payload,
        stopFence: AgentRunStartStopFence? = nil,
        deferredProviderInput: PreparedProviderInput? = nil,
        materializedUserItemIDs: [UUID] = [],
        acpManagedContext: ACPManagedFollowUpContext? = nil
    ) {
        self.id = id
        self.payload = payload
        self.stopFence = stopFence
        self.deferredProviderInput = deferredProviderInput
        self.materializedUserItemIDs = materializedUserItemIDs
        self.acpManagedContext = acpManagedContext
    }

    init(
        deferredTurn: AgentQueuedComposerTurn,
        id: UUID = UUID(),
        stopFence: AgentRunStartStopFence? = nil
    ) {
        self.id = id
        payload = .deferredLocalComposer(deferredTurn)
        self.stopFence = stopFence
        deferredProviderInput = nil
        materializedUserItemIDs = []
        acpManagedContext = nil
    }

    init(
        id: UUID = UUID(),
        providerText: String,
        localDraftText: String?,
        stopFence: AgentRunStartStopFence? = nil,
        skipsSlashExpansion: Bool = false,
        materializedUserItemIDs: [UUID] = [],
        acpManagedContext: ACPManagedFollowUpContext? = nil
    ) {
        self.id = id
        payload = .materialized(
            providerText: providerText,
            localDraftText: localDraftText,
            skipsSlashExpansion: skipsSlashExpansion
        )
        self.stopFence = stopFence
        deferredProviderInput = nil
        self.materializedUserItemIDs = materializedUserItemIDs
        self.acpManagedContext = acpManagedContext
    }

    static func deferredLocalComposer(
        id: UUID = UUID(),
        _ turn: AgentQueuedComposerTurn,
        stopFence: AgentRunStartStopFence? = nil
    ) -> Self {
        Self(id: id, payload: .deferredLocalComposer(turn), stopFence: stopFence)
    }

    func retainingStopFence(_ fence: AgentRunStartStopFence) -> Self {
        Self(
            id: id, payload: payload, stopFence: fence,
            deferredProviderInput: deferredProviderInput,
            materializedUserItemIDs: materializedUserItemIDs,
            acpManagedContext: acpManagedContext
        )
    }

    init(stringLiteral value: String) {
        self.init(providerText: value, localDraftText: value)
    }

    static func providerOnly(_ text: String) -> Self {
        Self(providerText: text, localDraftText: nil)
    }

    /// Deferred local-composer turns and managed ACP rollovers compare by unique `id` so two
    /// identical queued messages are never conflated; plain materialized entries retain
    /// `ExpressibleByStringLiteral` compatibility.
    static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.isDeferredLocalComposer || rhs.isDeferredLocalComposer
            || lhs.acpManagedContext != nil || rhs.acpManagedContext != nil
        {
            return lhs.id == rhs.id && lhs.payload == rhs.payload && lhs.stopFence == rhs.stopFence
                && lhs.deferredProviderInput == rhs.deferredProviderInput
        }
        return lhs.payload == rhs.payload && lhs.stopFence == rhs.stopFence
    }
}
