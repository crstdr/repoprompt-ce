import Combine
import Foundation
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptSettingsCore

struct ComputerUseHelperModel: Identifiable, Equatable {
    let model: String
    let effort: CodexReasoningEffort
    let label: String
    var id: String {
        "codexExec:\(model)-\(effort.rawValue)"
    }

    static func choices(in models: [CodexAppServerClient.RemoteModel]) -> [Self] {
        var seen: Set<String> = []
        return models.flatMap { record in
            record.supportedReasoningEfforts.compactMap { advertised in
                guard let effort = CodexReasoningEffort(rawValue: advertised.reasoningEffort), !record.model.isEmpty else { return nil }
                let choice = Self(model: record.model, effort: effort, label: "\(record.displayName) \(effort.displayName)")
                return seen.insert(choice.id).inserted ? choice : nil
            }
        }
    }

    func matches(modelRaw: String?, effortRaw: String?) -> Bool {
        guard let modelRaw else { return false }
        let parsed = CodexModelSpecifier(raw: modelRaw)
        return parsed.baseModel == model && parsed.serviceTier == nil
            && (effortRaw ?? parsed.reasoningEffort?.rawValue) == effort.rawValue
    }

    static func resolve(saved: String?, in models: [CodexAppServerClient.RemoteModel]) -> Self? {
        let options = choices(in: models)
        if let saved { return options.first { $0.id == saved } }
        return options.first { $0.model == "gpt-6.1-terra" && $0.effort == .high }
    }
}

@MainActor
final class ComputerUseHelperCoordinator {
    nonisolated static let exactParentMessage = "Computer Use helper requires the exact live parent chat."
    nonisolated static let privatePromptMessage = "Computer Use helper prompts require the user in RepoPrompt."
    static let consentMessage = "Computer Use helper requires consent in the parent chat."
    static let withdrawnMessage = "Computer Use route is no longer current. Retry from the parent chat."
    static let busyMessage = "Computer Use helper is busy or retiring. Retry after it settles."
    static let unavailableMessage = "Computer Use helper unavailable. Ask the user to check Computer Use settings."

    private var policyObservation: AnyCancellable?

    init(settings: GlobalSettingsStore? = nil) {
        policyObservation = settings?.computerUseHelperPolicyChanges.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.invalidatePolicy() }
        }
    }

    struct Parent: Equatable {
        let workspaceID: UUID
        let sessionID: UUID
        let tab: ObjectIdentifier
        let writerIncarnation: UInt64
        let providerBinding: UUID
        var persistentBindingGeneration: UUID?
    }

    final class Grant {
        let parent: Parent
        fileprivate let policyEpoch: UUID
        fileprivate let remainsCurrent: (() -> Bool)?
        fileprivate var revoked = false
        fileprivate var noticePending = true

        fileprivate init(parent: Parent, policyEpoch: UUID, remainsCurrent: (() -> Bool)?) {
            self.parent = parent
            self.policyEpoch = policyEpoch
            self.remainsCurrent = remainsCurrent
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
        var recoveryID: UUID?
        var revokeProducer: (() -> Void)?
    }

    private(set) var policyEpoch = UUID()
    private var holder: Holder?

    var phase: Phase? {
        holder?.phase
    }

    func issueGrant(for parent: Parent, remainsCurrent: (() -> Bool)? = nil) -> Grant {
        Grant(parent: parent, policyEpoch: policyEpoch, remainsCurrent: remainsCurrent)
    }

    func allows(_ grant: Grant, parent: Parent) -> Bool {
        grant.policyEpoch == policyEpoch && !grant.revoked && grant.parent == parent && grant.remainsCurrent?() != false
    }

    func takeNotice(for grant: Grant, parent: Parent) -> String? {
        guard allows(grant, parent: parent), grant.noticePending else { return nil }
        grant.noticePending = false
        return "Computer Use allowed for this chat. Use agent_run with op=start and computer_use=true, or steer its existing helper. The user answers helper prompts."
    }

    func revoke(_ grant: Grant) {
        grant.revoked = true
        if holder?.grant === grant, holder?.phase != .retiring {
            let revoke = holder?.revokeProducer
            holder?.phase = .retiring
            revoke?()
        }
    }

    func invalidatePolicy() {
        policyEpoch = UUID()
        if holder?.phase != .retiring {
            let revoke = holder?.revokeProducer
            holder?.phase = .retiring
            revoke?()
        }
    }

    func registerRevocation(for reservation: Reservation, _ revoke: @escaping () -> Void) -> Bool {
        guard holder?.reservation == reservation, holder?.phase == .reserved, holder?.revokeProducer == nil else { return false }
        holder?.revokeProducer = revoke
        return true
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

    func permitsPreparation(_ reservation: Reservation, parent: Parent) -> Bool {
        guard let holder, holder.reservation == reservation, holder.phase != .retiring else { return false }
        return allows(holder.grant, parent: parent)
    }

    func permitsExecution(_ reservation: Reservation, parent: Parent) -> Bool {
        holder?.phase == .accepted && permitsPreparation(reservation, parent: parent)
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

    func recordProvisionalRecovery(_ recoveryID: UUID, for reservation: Reservation) {
        guard holder?.reservation == reservation, holder?.recoveryID == nil else { return }
        holder?.recoveryID = recoveryID
    }

    /// A retry can finish before its failed producer returns. Remember the exact receipt, but
    /// the native and producer fences still decide whether the slot can be released.
    func confirmProvisionalRecovery(_ recoveryID: UUID) {
        guard holder?.recoveryID == recoveryID else { return }
        holder?.provisionalDiscarded = true
        releaseIfSettled()
    }

    func confirmNoProvisionalRecovery(_ reservation: Reservation) {
        guard holder?.reservation == reservation, holder?.recoveryID == nil else { return }
        confirmProvisionalDiscard(reservation)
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
