import Foundation

@MainActor
final class ComputerUseHelperCoordinator {
    nonisolated static let exactParentMessage = "Computer Use helper requires the exact live parent chat."
    nonisolated static let privatePromptMessage = "Computer Use helper prompts require the user in RepoPrompt."

    struct Parent: Equatable {
        let workspaceID: UUID
        let sessionID: UUID
        let tab: ObjectIdentifier
        let writerIncarnation: UInt64
        let providerBinding: UUID
    }

    final class Grant {
        let parent: Parent
        fileprivate let policyEpoch: UUID
        fileprivate var revoked = false

        fileprivate init(parent: Parent, policyEpoch: UUID) {
            self.parent = parent
            self.policyEpoch = policyEpoch
        }
    }

    struct Reservation: Equatable {
        fileprivate let id: UUID
    }

    enum Phase: Equatable {
        case reserved, accepted, retiring
    }

    private struct Holder {
        let reservation: Reservation
        let grant: Grant
        var phase: Phase = .reserved
        var producerID: UUID?
        var producerSettled = false
        var nativeRetired = false
        var provisionalDiscarded: Bool
    }

    private var policyEpoch = UUID()
    private var holder: Holder?

    var phase: Phase? {
        holder?.phase
    }

    func issueGrant(for parent: Parent) -> Grant {
        Grant(parent: parent, policyEpoch: policyEpoch)
    }

    func allows(_ grant: Grant, parent: Parent) -> Bool {
        grant.policyEpoch == policyEpoch && !grant.revoked && grant.parent == parent
    }

    func revoke(_ grant: Grant) {
        grant.revoked = true
        if holder?.grant === grant { holder?.phase = .retiring }
    }

    func invalidatePolicy() {
        policyEpoch = UUID()
        holder?.phase = .retiring
    }

    func reserve(_ grant: Grant, parent: Parent, requiresDiscard: Bool) -> Reservation? {
        guard holder == nil, allows(grant, parent: parent) else { return nil }
        let reservation = Reservation(id: UUID())
        holder = Holder(reservation: reservation, grant: grant, provisionalDiscarded: !requiresDiscard)
        return reservation
    }

    /// Register possible publication before suspension. Retirement cannot treat an absent
    /// controller as evidence that this producer will not publish one later.
    func installProducer(_ producerID: UUID, for reservation: Reservation) -> Bool {
        guard holder?.reservation == reservation, holder?.phase == .reserved, holder?.producerID == nil else { return false }
        holder?.producerID = producerID
        return true
    }

    /// Call in the same synchronous gate as irreversible enqueue and route validation.
    func accept(_ reservation: Reservation, parent: Parent, producerID: UUID) -> Bool {
        guard let holder, holder.reservation == reservation, holder.phase == .reserved,
              holder.producerID == producerID, !holder.producerSettled,
              allows(holder.grant, parent: parent)
        else { return false }
        self.holder?.phase = .accepted
        self.holder?.provisionalDiscarded = true
        return true
    }

    func beginRetirement(_ reservation: Reservation) {
        guard holder?.reservation == reservation else { return }
        holder?.phase = .retiring
        if holder?.producerID == nil { holder?.producerSettled = true }
        releaseIfSettled()
    }

    func settleProducer(_ producerID: UUID, for reservation: Reservation) {
        guard holder?.reservation == reservation, holder?.producerID == producerID else { return }
        holder?.producerSettled = true
        holder?.phase = .retiring
        releaseIfSettled()
    }

    /// Only after the producer is fenced from publication, and the captured native
    /// generation has exited (or the producer proves there was none).
    func confirmNativeRetired(_ reservation: Reservation) {
        guard holder?.reservation == reservation, holder?.phase == .retiring,
              holder?.producerSettled == true
        else { return }
        holder?.nativeRetired = true
        releaseIfSettled()
    }

    func confirmProvisionalDiscard(_ reservation: Reservation) {
        guard holder?.reservation == reservation, holder?.phase == .retiring else { return }
        holder?.provisionalDiscarded = true
        releaseIfSettled()
    }

    private func releaseIfSettled() {
        guard let holder, holder.phase == .retiring,
              holder.producerSettled, holder.nativeRetired, holder.provisionalDiscarded
        else { return }
        self.holder = nil
    }
}
