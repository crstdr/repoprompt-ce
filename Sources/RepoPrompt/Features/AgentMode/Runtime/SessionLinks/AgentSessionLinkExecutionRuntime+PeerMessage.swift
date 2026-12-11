import Combine
import Foundation
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

struct AgentPeerMessageEntry {
    let id = UUID()
    let sender: DomainAgentSessionLinkEndpointIdentity
    let recipient: DomainAgentSessionLinkEndpointIdentity
    let metadata: AgentExternalInputMetadata
    let body: String
}

struct AgentPeerTurnBudget {
    static let limit = 8
    static let historyVisitLimit = 1024
    private var epoch: UInt64
    private var count: Int

    init(currentEpoch: UInt64 = 0, retainedCount: Int = 0) {
        epoch = currentEpoch
        count = retainedCount
    }

    /// Current working rows own the mutable suffix, including a composer stamp newer than
    /// the canonical projection. Compacted request anchors own the history outside that suffix.
    static func retainedCount(
        workingItems: [AgentChatItem], transcript: AgentTranscript,
        liveItemIDs: Set<UUID>, hiddenItemIDs: Set<UUID>
    ) -> (count: Int, workingVisits: Int, canonicalVisits: Int) {
        var working = HistoryCursor(rows: workingItems[...])
        var canonical = HistoryCursor(rows: transcript.turns[...])
        var live = working.next { $0.kind == .user ? $0 : nil }
        var saved = canonical.next { turn in turn.request.map { (request: $0, tier: turn.retentionTier) } }
        var count = 0
        while true {
            // A missing lookahead with unread rows cannot prove the order of the next request.
            if (live == nil && !working.rows.isEmpty) || (saved == nil && !canonical.rows.isEmpty) {
                count = limit
                break
            }
            let takeLive = live.map { item in
                saved.map { (item.sequenceIndex, item.timestamp) >= ($0.request.sequenceIndex, $0.request.timestamp) } ?? true
            } ?? false
            let request: AgentTranscriptRequestAnchor?
            if takeLive, let item = live {
                request = AgentTranscriptRequestAnchor(from: item)
            } else if let anchor = saved {
                request = anchor.tier != .full && !liveItemIDs.contains(anchor.request.id) ? anchor.request : nil
            } else {
                break
            }
            if let request, !hiddenItemIDs.contains(request.id) {
                if request.externalInputMetadata?.origin == .peerAgent {
                    count += 1
                    if count == limit { break }
                } else if AgentSessionLinkRetainedLocalInputIndex.isEligibleUserInput(
                    origin: request.userInputOrigin, hasNonLocalProvenance: request.hasNonLocalProvenance
                ) {
                    break
                }
            }
            if takeLive {
                live = working.next { $0.kind == .user ? $0 : nil }
            } else {
                saved = canonical.next { turn in turn.request.map { (request: $0, tier: turn.retentionTier) } }
            }
        }
        return (count, working.visits, canonical.visits)
    }

    private struct HistoryCursor<Row> {
        var rows: ArraySlice<Row>
        private(set) var visits = 0

        mutating func next<Match>(_ match: (Row) -> Match?) -> Match? {
            while visits < AgentPeerTurnBudget.historyVisitLimit, let row = rows.popLast() {
                visits += 1
                if let result = match(row) { return result }
            }
            return nil
        }
    }

    func count(currentEpoch: UInt64) -> Int {
        epoch == currentEpoch ? count : 0
    }

    mutating func reserve(currentEpoch: UInt64) -> Bool {
        guard count(currentEpoch: currentEpoch) < Self.limit else { return false }
        if epoch != currentEpoch {
            epoch = currentEpoch
            count = 0
        }
        count += 1
        return true
    }

    mutating func refund(reservationEpoch: UInt64, currentEpoch: UInt64) {
        guard epoch == reservationEpoch, epoch == currentEpoch, count > 0 else { return }
        count -= 1
    }
}

enum AgentPeerMessageOutcome: Equatable {
    enum Refusal: String {
        case messagePending = "message_pending"
        case messageQueueFull = "message_queue_full"
        case turnBudgetExhausted = "turn_budget_exhausted"
    }

    case sent, queued(paused: Bool), refused(Refusal), unavailable, notConfirmed, recordedNotStarted, notDelivered
}

extension AgentSessionLinkExecutionRuntime {
    @MainActor
    private final class PeerEffectResult {
        var outcome: AgentPeerMessageOutcome = .notDelivered
    }

    private func peerTurnCount(_ endpoint: DomainAgentSessionLinkEndpointIdentity, session: AgentTabSession) -> Int {
        peerTurnBudgets[endpoint]?.count(currentEpoch: session.peerTurnBudgetEpoch) ?? 0
    }

    func submitPeerMessage(_ entry: AgentPeerMessageEntry) async -> AgentPeerMessageOutcome {
        guard scope?.isRetiring == false, scope?.hasReleasedWriterClaims == false, commands.isAvailable(),
              GlobalSettingsStore.shared.agentMessagingEnabled(),
              peerEndpointIsEligible(entry.sender),
              peerEndpointIsEligible(entry.recipient),
              let session = admit(endpoint: entry.recipient)?.writer.session
        else { return .unavailable }
        // Only first eligible ingress for this loaded binding reads history. A cached zero
        // and a reset epoch both stay cached; readiness redrives never seed a budget.
        if peerTurnBudgets[entry.recipient] == nil {
            peerTurnBudgets[entry.recipient] = AgentPeerTurnBudget(
                currentEpoch: session.peerTurnBudgetEpoch,
                retainedCount: AgentPeerTurnBudget.retainedCount(
                    workingItems: session.items, transcript: session.transcript, liveItemIDs: session.liveItemIDs,
                    hiddenItemIDs: Set(session.pendingPreDispatchMaterializedUserItemIDs.values)
                ).count
            )
        }
        if peerTurnCount(entry.recipient, session: session) >= AgentPeerTurnBudget.limit {
            return .refused(.turnBudgetExhausted)
        }
        peerMessages[entry.recipient]?.removeAll { !self.peerEndpointIsEligible($0.sender) }
        let queue = peerMessages[entry.recipient, default: []]
        guard !queue.contains(where: { $0.sender.sessionID == entry.sender.sessionID }) else { return .refused(.messagePending) }
        guard queue.count < AgentSessionLinkPassiveStatusNotices.maximumPendingOverseerMessageCount else { return .refused(.messageQueueFull) }
        peerMessages[entry.recipient, default: []].append(entry)
        if let (id, task, result) = admitPeerMessage(for: entry.recipient), id == entry.id {
            await task.value
            return result.outcome
        }
        return .queued(paused: GlobalSettingsStore.shared.automaticWakesPaused())
    }

    /// The only budget reservation point; no suspension occurs before the composer claim and charge.
    @discardableResult
    private func admitPeerMessage(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> (UUID, Task<Void, Never>, PeerEffectResult)? {
        guard !peerInFlight.contains(endpoint) else { return nil }
        guard scope?.isRetiring == false, scope?.hasReleasedWriterClaims == false, commands.isAvailable(),
              GlobalSettingsStore.shared.agentMessagingEnabled(),
              peerEndpointIsEligible(endpoint),
              let session = admit(endpoint: endpoint)?.writer.session,
              peerTurnCount(endpoint, session: session) < AgentPeerTurnBudget.limit
        else {
            dropPeerQueue(endpoint)
            return nil
        }
        peerMessages[endpoint]?.removeAll { !self.peerEndpointIsEligible($0.sender) }
        guard let entry = peerMessages[endpoint]?.first else {
            dropPeerQueue(endpoint)
            return nil
        }
        let stopFence = AgentRunStartStopFence(session: session)
        guard !GlobalSettingsStore.shared.automaticWakesPaused(),
              stopFence.permitsStart(of: session),
              !session.hasBindingBlockingInteraction,
              Self.agentSessionLinkPeriodicWakeSessionIsIdle(session),
              !session.claudeContextBlocksAutoWake,
              let target = makeComposerSubmitTarget(tabID: session.tabID, session: session),
              target.expectedSourceAgentSessionID == endpoint.sessionID,
              let claim = claimComposerSubmitAttempt(.init(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""))
        else {
            observePeerReadiness(endpoint, session: session)
            return nil
        }
        let epoch = session.peerTurnBudgetEpoch
        guard peerTurnBudgets[endpoint]?.reserve(currentEpoch: epoch) == true else {
            releaseComposerSubmitClaim(claim)
            dropPeerQueue(endpoint)
            return nil
        }
        let queuedAtExhaustion = peerTurnCount(endpoint, session: session) == AgentPeerTurnBudget.limit
            ? Set(peerMessages[endpoint, default: []].dropFirst().map(\.id)) : []
        peerInFlight.insert(endpoint)
        let result = PeerEffectResult()
        let task = Task { @MainActor in
            var leaveQueued = false
            var keptCharge = false
            defer {
                pendingSendEffects.removeValue(forKey: entry.id)
                peerInFlight.remove(endpoint)
                if !peerBudgetBindingIsCurrent(endpoint) { peerTurnBudgets.removeValue(forKey: endpoint) }
                if !leaveQueued { peerMessages[endpoint]?.removeAll { $0.id == entry.id } }
                // These entries were waiting when the last slot was consumed. Do not let a
                // later composer settlement resurrect them or discard its newly queued peers.
                if keptCharge { peerMessages[endpoint]?.removeAll { queuedAtExhaustion.contains($0.id) } }
                if peerMessages[endpoint]?.isEmpty != false {
                    dropPeerQueue(endpoint)
                }
                scope?.noteSettlementChanged()
                Task { @MainActor [weak self] in
                    _ = self?.admitPeerMessage(for: endpoint)
                }
            }
            guard let envelope = AgentPeerMessageEnvelope.render(metadata: entry.metadata, timestamp: Date(), body: entry.body) else {
                releaseComposerSubmitClaim(claim)
                refundPeerTurn(endpoint, epoch: epoch, session: session)
                return
            }
            let entryIsCurrent: @MainActor () -> Bool = {
                GlobalSettingsStore.shared.agentMessagingEnabled()
                    && self.peerMessages[endpoint]?.contains(where: { $0.id == entry.id }) == true
                    && self.scope?.isRetiring == false
                    && stopFence.permitsStart(of: session)
                    && session.runState != .waitingForUser
                    && !session.hasBindingBlockingInteraction
                    && self.peerEndpointIsEligible(entry.sender)
                    && self.peerEndpointIsEligible(endpoint)
            }
            let fence: @MainActor () -> Bool = {
                !GlobalSettingsStore.shared.automaticWakesPaused() && entryIsCurrent()
            }
            let outcome = await persistAndStartNoncomposerTurn(
                session: session, tabID: endpoint.tabID, workspaceID: endpoint.workspaceID,
                claim: claim, displayText: entry.body, providerMessage: envelope,
                workflow: nil, attribution: nil, externalInputMetadata: entry.metadata,
                stopFence: stopFence, prePersistIsCurrent: fence, dispatchIsCurrent: fence
            )
            switch outcome {
            case let .delivered(delivery):
                keptCharge = true
                result.outcome = delivery.deliveryState == .runStarted && delivery.physicalDispatch == .dispatched
                    ? .sent : .recordedNotStarted
            case .blocked(.persistenceIndeterminate):
                keptCharge = true
                result.outcome = .notConfirmed
            case .blocked(.persistenceFailed):
                refundPeerTurn(endpoint, epoch: epoch, session: session)
                result.outcome = .notDelivered
            case .blocked:
                refundPeerTurn(endpoint, epoch: epoch, session: session)
                leaveQueued = GlobalSettingsStore.shared.automaticWakesPaused() && entryIsCurrent()
                result.outcome = leaveQueued ? .queued(paused: true) : .unavailable
            }
        }
        pendingSendEffects[entry.id] = PendingSendEffect(sessionIdentity: ObjectIdentifier(session), task: task)
        return (entry.id, task, result)
    }

    private func refundPeerTurn(_ endpoint: DomainAgentSessionLinkEndpointIdentity, epoch: UInt64, session: AgentTabSession) {
        peerTurnBudgets[endpoint]?.refund(reservationEpoch: epoch, currentEpoch: session.peerTurnBudgetEpoch)
    }

    private func observePeerReadiness(_ endpoint: DomainAgentSessionLinkEndpointIdentity, session: AgentTabSession) {
        guard peerReadinessObservations[endpoint] == nil else { return }
        peerReadinessObservations[endpoint] = session.monitorReadinessChangePublisher.sink { [weak self] _ in
            Task { @MainActor in _ = self?.admitPeerMessage(for: endpoint) }
        }
    }

    func redrivePeerMessages() {
        for endpoint in Array(peerMessages.keys) {
            admitPeerMessage(for: endpoint)
        }
    }

    private func dropPeerQueue(_ endpoint: DomainAgentSessionLinkEndpointIdentity) {
        peerMessages.removeValue(forKey: endpoint)
        peerReadinessObservations.removeValue(forKey: endpoint)
    }

    func dropAllPeerMessages() {
        peerMessages.removeAll()
        peerReadinessObservations.removeAll()
    }

    func prunePeerMessages() {
        for endpoint in Array(peerMessages.keys) {
            if !peerEndpointIsEligible(endpoint) {
                dropPeerQueue(endpoint)
            } else {
                peerMessages[endpoint]?.removeAll { !self.peerEndpointIsEligible($0.sender) }
                if peerMessages[endpoint]?.isEmpty != false { dropPeerQueue(endpoint) }
            }
        }
        // Keep an in-flight reservation until settlement, even if writer admission is
        // temporarily lost. Otherwise reacquisition could seed against an unsettled write.
        peerTurnBudgets = peerTurnBudgets.filter { peerInFlight.contains($0.key) || peerBudgetBindingIsCurrent($0.key) }
    }

    private func peerBudgetBindingIsCurrent(_ endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard let scope, !scope.hasReleasedWriterClaims, let session = scope.sessions[endpoint.tabID],
              let binding = session.persistentSessionBindingIdentity else { return false }
        return binding.sessionID == endpoint.sessionID && binding.workspaceID == endpoint.workspaceID
            && binding.generation == endpoint.persistentBindingGeneration
            && session.bindingTransitionGeneration == endpoint.bindingTransitionGeneration
    }
}
