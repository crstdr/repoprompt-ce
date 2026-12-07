import Foundation
import RepoPromptDomainRuntime

/// Snapshot of a user-authored composer message queued for turn-boundary delivery.
/// No `.user` transcript row exists until the queued item is actually materialized at dispatch.
struct AgentQueuedComposerTurn: Equatable {
    let rawDraftText: String
    let displayText: String
    let composedBaseText: String
    let taggedFileAttachments: [AgentTaggedFileAttachment]
    let workflow: AgentWorkflowDefinition?
    let workflowMutationGeneration: UInt64?
    let repromptedText: String?
    let repromptAudit: AgentAutomationTurnAudit.Reprompt?
    let skipsSlashExpansion: Bool

    var persistedRecoveryRepresentation: AgentPersistedQueuedComposerTurn {
        persistedRecoveryRepresentation(id: UUID())
    }

    func persistedRecoveryRepresentation(id: UUID) -> AgentPersistedQueuedComposerTurn {
        AgentPersistedQueuedComposerTurn(
            id: id,
            rawDraftText: repromptedText ?? rawDraftText,
            taggedFileAttachments: taggedFileAttachments,
            workflowID: workflow?.id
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
    /// Retains the producer's original Stop generation across terminal follow-up handoffs.
    let stopFence: AgentRunStartStopFence?

    var providerText: String {
        switch payload {
        case let .materialized(providerText, _, _):
            providerText
        case let .deferredLocalComposer(turn):
            turn.composedBaseText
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
            turn.skipsSlashExpansion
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

    init(
        id: UUID = UUID(),
        payload: Payload,
        stopFence: AgentRunStartStopFence? = nil
    ) {
        self.id = id
        self.payload = payload
        self.stopFence = stopFence
    }

    init(
        deferredTurn: AgentQueuedComposerTurn,
        id: UUID = UUID(),
        stopFence: AgentRunStartStopFence? = nil
    ) {
        self.id = id
        payload = .deferredLocalComposer(deferredTurn)
        self.stopFence = stopFence
    }

    init(
        id: UUID = UUID(),
        providerText: String,
        localDraftText: String?,
        stopFence: AgentRunStartStopFence? = nil,
        skipsSlashExpansion: Bool = false
    ) {
        self.id = id
        payload = .materialized(
            providerText: providerText,
            localDraftText: localDraftText,
            skipsSlashExpansion: skipsSlashExpansion
        )
        self.stopFence = stopFence
    }

    static func deferredLocalComposer(
        id: UUID = UUID(),
        _ turn: AgentQueuedComposerTurn,
        stopFence: AgentRunStartStopFence? = nil
    ) -> Self {
        Self(id: id, payload: .deferredLocalComposer(turn), stopFence: stopFence)
    }

    func retainingStopFence(_ fence: AgentRunStartStopFence) -> Self {
        Self(id: id, payload: payload, stopFence: fence)
    }

    init(stringLiteral value: String) {
        self.init(providerText: value, localDraftText: value)
    }

    static func providerOnly(_ text: String) -> Self {
        Self(providerText: text, localDraftText: nil)
    }

    /// Value equality stays compatible with `ExpressibleByStringLiteral` and existing callers.
    /// Reservation, cancel, and promote paths match explicitly by `id`.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.payload == rhs.payload && lhs.stopFence == rhs.stopFence
    }
}
