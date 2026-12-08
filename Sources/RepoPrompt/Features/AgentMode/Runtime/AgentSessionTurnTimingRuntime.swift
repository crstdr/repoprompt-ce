import Foundation

struct AgentTurnUserAnchorRollbackState {
    struct CompletedFooter {
        let anchor: AgentTabSession.AgentTurnRuntimeAnchor
        let footerItemID: UUID?
        let previousFooter: AgentMessageRuntimeFooter?
        let writtenFooter: AgentMessageRuntimeFooter?
    }

    let userItemID: UUID
    let previousActiveAgentRunStartedAt: Date?
    var completedFooters: [CompletedFooter] = []
    var restartedElapsedTimerAt: Date?
}

/// Shared turn timing and conditional rollback; presentation only observes mutations.
@MainActor
final class AgentSessionTurnTimingRuntime {
    typealias TabSession = AgentTabSession
    let presentation: AgentSessionPresentationRuntime
    init(presentation: AgentSessionPresentationRuntime) {
        self.presentation = presentation
    }

    func recordAgentTurnUserAnchor(
        for session: TabSession,
        userItem: AgentChatItem
    ) -> AgentTurnUserAnchorRollbackState {
        var rollback = AgentTurnUserAnchorRollbackState(
            userItemID: userItem.id,
            previousActiveAgentRunStartedAt: session.activeAgentRunStartedAt
        )
        if session.runState == .running {
            if let completedFooter = completeNextAgentTurnRuntimeFooterIfNeeded(
                for: session,
                endedAt: userItem.timestamp,
                maxSequenceIndexExclusive: userItem.sequenceIndex
            ) {
                rollback.completedFooters.append(completedFooter)
            }
        }

        if shouldRestartActiveAgentRunElapsedTimer(for: session) {
            let startedAtBeforeRestart = session.activeAgentRunStartedAt
            restartActiveAgentRunElapsedTimer(for: session, startedAt: userItem.timestamp)
            if session.activeAgentRunStartedAt != startedAtBeforeRestart {
                rollback.restartedElapsedTimerAt = session.activeAgentRunStartedAt
            }
        }

        let anchor = TabSession.AgentTurnRuntimeAnchor(
            userItemID: userItem.id,
            userSequenceIndex: userItem.sequenceIndex,
            startedAt: userItem.timestamp,
            responseSequenceFloor: userItem.sequenceIndex < session.nextSequenceIndex ? session.nextSequenceIndex - 1 : nil
        )
        if session.runState == .waitingForUser,
           !session.pendingTurnRuntimeAnchors.isEmpty
        {
            if let completedFooter = completeNextAgentTurnRuntimeFooterIfNeeded(
                for: session,
                endedAt: userItem.timestamp,
                maxSequenceIndexExclusive: userItem.sequenceIndex
            ) {
                rollback.completedFooters.append(completedFooter)
            }
        }
        if let last = session.pendingTurnRuntimeAnchors.last, last.userSequenceIndex > anchor.userSequenceIndex,
           let index = session.pendingTurnRuntimeAnchors.firstIndex(where: { $0.userSequenceIndex > anchor.userSequenceIndex })
        {
            session.pendingTurnRuntimeAnchors.insert(anchor, at: index)
        } else {
            session.pendingTurnRuntimeAnchors.append(anchor)
        }
        return rollback
    }

    func rollbackAgentTurnUserAnchor(
        _ rollback: AgentTurnUserAnchorRollbackState,
        session: TabSession
    ) {
        session.pendingTurnRuntimeAnchors.removeAll { $0.userItemID == rollback.userItemID }
        for completedFooter in rollback.completedFooters.reversed() {
            if let footerItemID = completedFooter.footerItemID {
                guard let writtenFooter = completedFooter.writtenFooter,
                      session.agentMessageRuntimeFootersByItemID[footerItemID] == writtenFooter
                else {
                    // A newer runtime mutation won this footer. Keep the
                    // consumed anchor consumed as part of the same atomic
                    // decision so it cannot be attributed a second time.
                    continue
                }
                session.agentMessageRuntimeFootersByItemID[footerItemID] = completedFooter.previousFooter
            }
            // Reinsert the consumed anchor only while its user item and active
            // turn still exist. A back-to-back rejected submission may have
            // already removed that optimistic bubble, while a terminal runtime
            // transition may have made the anchor no longer pending work.
            if session.runState.isActive,
               session.items.contains(where: { $0.id == completedFooter.anchor.userItemID }),
               !session.pendingTurnRuntimeAnchors.contains(where: {
                   $0.userItemID == completedFooter.anchor.userItemID
               })
            {
                session.pendingTurnRuntimeAnchors.insert(completedFooter.anchor, at: 0)
            }
        }
        if let restartedElapsedTimerAt = rollback.restartedElapsedTimerAt {
            if session.activeAgentRunStartedAt == restartedElapsedTimerAt {
                let restoredStartedAt: Date? = if let deferredRollback = session.deferredActiveAgentRunTimerRollback {
                    deferredRollback.originalStartedAt
                } else {
                    rollback.previousActiveAgentRunStartedAt
                }
                session.deferredActiveAgentRunTimerRollback = nil
                session.activeAgentRunStartedAt = restoredStartedAt
                presentation.elapsedTimeChanged(session)
            } else if session.deferredActiveAgentRunTimerRollback == nil,
                      let activeAgentRunStartedAt = session.activeAgentRunStartedAt,
                      session.pendingTurnRuntimeAnchors.contains(where: {
                          $0.startedAt == activeAgentRunStartedAt
                      })
            {
                // A later optimistic submission owns the visible timer. Carry
                // this rejection's original baseline forward so rejection of
                // that later submission skips this already-rejected timestamp.
                session.deferredActiveAgentRunTimerRollback = .init(
                    originalStartedAt: rollback.previousActiveAgentRunStartedAt
                )
            }
        }
        presentation.requestUIRefresh(for: session, urgent: true)
    }

    func shouldRestartActiveAgentRunElapsedTimer(for session: TabSession) -> Bool {
        session.runState == .running
    }

    func restartActiveAgentRunElapsedTimer(for session: TabSession, startedAt: Date) {
        guard session.activeAgentRunStartedAt != startedAt else { return }
        session.activeAgentRunStartedAt = startedAt
        presentation.elapsedTimeChanged(session)
        presentation.requestUIRefresh(for: session, urgent: true)
    }

    /// An immediate delivery of an already-materialized request advances the physical turn boundary.
    /// Only the exact converted batch can claim this transition; other queued work remains pending.
    func advanceMaterializedInstructionDelivery(for session: TabSession, userItemIDs: [UUID], deliveredAt: Date) {
        let deliveredIDs = Set(userItemIDs)
        guard !deliveredIDs.isEmpty,
              session.pendingTurnRuntimeAnchors.contains(where: { deliveredIDs.contains($0.userItemID) })
        else { return }
        let boundary = session.nextSequenceIndex
        let excludedIDs = queuedMaterializedUserItemIDs(for: session).union(deliveredIDs)
        while completeNextDeliveredAnchor(
            for: session, endedAt: deliveredAt, maxSequenceIndexExclusive: boundary, excluding: excludedIDs
        ) != nil {}
        // A fallback can deliver a newer source row before an older queued row. Move only
        // the now-delivered anchors to the delivery tail and leave queued siblings untouched.
        let delivered = session.pendingTurnRuntimeAnchors.filter { deliveredIDs.contains($0.userItemID) }
        session.pendingTurnRuntimeAnchors.removeAll { deliveredIDs.contains($0.userItemID) }
        session.pendingTurnRuntimeAnchors.append(contentsOf: delivered.map { anchor in
            anchorAtDeliveryBoundary(anchor, boundary: boundary)
        })
    }

    private func anchorAtDeliveryBoundary(_ anchor: TabSession.AgentTurnRuntimeAnchor, boundary: Int) -> TabSession.AgentTurnRuntimeAnchor {
        var anchor = anchor
        anchor.responseSequenceFloor = boundary - 1
        return anchor
    }

    /// Typed follow-ups start after the preceding run's terminal settlement. Establish the
    /// exact materialized anchor's response boundary before provider events can arrive, and
    /// restore only its own unchanged boundary if the transport proves no write occurred.
    func materializedFollowUpDispatchObservation(
        for session: TabSession, instruction: AgentRunPendingInstruction
    ) -> AgentRunDispatchObservation? {
        let deliveredIDs = Set(instruction.materializedUserItemIDs)
        guard !deliveredIDs.isEmpty else { return nil }
        let binding = session.persistentSessionBindingIdentity
        var attemptOwner: AgentRunOwnership?
        var changes: [(original: TabSession.AgentTurnRuntimeAnchor, replacement: TabSession.AgentTurnRuntimeAnchor)] = []
        return AgentRunDispatchObservation(
            onBeginAttempt: { [weak self, weak session] in
                guard let self, let session, session.persistentSessionBindingIdentity == binding else { return }
                attemptOwner = session.activeRunOwnership
                let boundary = session.nextSequenceIndex
                for index in session.pendingTurnRuntimeAnchors.indices {
                    let original = session.pendingTurnRuntimeAnchors[index]
                    guard deliveredIDs.contains(original.userItemID) else { continue }
                    let replacement = anchorAtDeliveryBoundary(original, boundary: boundary)
                    changes.append((original, replacement))
                    session.pendingTurnRuntimeAnchors[index] = replacement
                }
            },
            onConfirmNotAttempted: { [weak session] in
                guard let session, session.persistentSessionBindingIdentity == binding,
                      session.activeRunOwnership == attemptOwner
                else { return }
                for change in changes.reversed() {
                    guard let index = session.pendingTurnRuntimeAnchors.firstIndex(of: change.replacement) else { continue }
                    session.pendingTurnRuntimeAnchors[index] = change.original
                }
            }
        )
    }

    func completeNextAgentTurnRuntimeFooterIfNeeded(
        for session: TabSession,
        endedAt: Date,
        maxSequenceIndexExclusive explicitMaxSequenceIndexExclusive: Int? = nil
    ) -> AgentTurnUserAnchorRollbackState.CompletedFooter? {
        completeNextDeliveredAnchor(
            for: session, endedAt: endedAt, maxSequenceIndexExclusive: explicitMaxSequenceIndexExclusive,
            excluding: queuedMaterializedUserItemIDs(for: session)
        )
    }

    private func queuedMaterializedUserItemIDs(for session: TabSession) -> Set<UUID> {
        Set(session.pendingInstructions.flatMap(\.materializedUserItemIDs))
    }

    private func completeNextDeliveredAnchor(
        for session: TabSession,
        endedAt: Date,
        maxSequenceIndexExclusive explicitMaxSequenceIndexExclusive: Int?,
        excluding excludedIDs: Set<UUID>
    ) -> AgentTurnUserAnchorRollbackState.CompletedFooter? {
        // A later queued row is not a delivered turn boundary, even when its source
        // sequence precedes the current response.
        guard let index = session.pendingTurnRuntimeAnchors.firstIndex(where: { !excludedIDs.contains($0.userItemID) }),
              explicitMaxSequenceIndexExclusive.map({ session.pendingTurnRuntimeAnchors[index].userSequenceIndex < $0 }) ?? true
        else { return nil }
        let anchor = session.pendingTurnRuntimeAnchors.remove(at: index)
        let responseFloor = anchor.responseSequenceFloor ?? anchor.userSequenceIndex
        let nextAnchorUpperBound = session.pendingTurnRuntimeAnchors.dropFirst(index).first { !excludedIDs.contains($0.userItemID) }.map {
            $0.responseSequenceFloor.map { $0 + 1 } ?? $0.userSequenceIndex
        }
        let upperBound = [explicitMaxSequenceIndexExclusive, nextAnchorUpperBound].compactMap(\.self).min()
        guard let target = session.items.last(where: { item in
            guard item.sequenceIndex > responseFloor else { return false }
            if let upperBound, item.sequenceIndex >= upperBound {
                return false
            }
            return item.hasDisplayableAssistantBody
        }) else {
            return AgentTurnUserAnchorRollbackState.CompletedFooter(
                anchor: anchor,
                footerItemID: nil,
                previousFooter: nil,
                writtenFooter: nil
            )
        }
        let previousFooter = session.agentMessageRuntimeFootersByItemID[target.id]
        let writtenFooter = AgentMessageRuntimeFooter(
            itemID: target.id,
            anchorDate: anchor.startedAt,
            completedDate: max(endedAt, anchor.startedAt),
            statusText: "Worked for"
        )
        session.agentMessageRuntimeFootersByItemID[target.id] = writtenFooter
        presentation.requestUIRefresh(for: session, urgent: true)
        return AgentTurnUserAnchorRollbackState.CompletedFooter(
            anchor: anchor,
            footerItemID: target.id,
            previousFooter: previousFooter,
            writtenFooter: writtenFooter
        )
    }
}
