// The safety-number review that stands between a changed identity key and a send
// (upstream blockSendUntilConversationsAreVerified, conversationStoppedByMissingVerification
// and verifyConversationsStoppingSend, shown in SafetyNumberChangeDialog).
//
// SignalCore's identity store already refuses to encrypt to a key the user has not approved;
// this is the asking: before the composer sends, and whenever any other send stopped for it.

import Foundation
import SignalCore
import SignalI18n
import SignalUI
import SwiftUI

/// One open review: the contacts whose safety number changed, and what the answer does.
@MainActor struct IdentityReview: Identifiable {
    let id = UUID()
    let owner: Messenger
    let contacts: [SafetyNumberChangeContact]
    let numbers: [String: SignalCore.SafetyNumber]
    let serviceIds: [String]
    var identities: [ReviewedIdentity] {
        serviceIds.compactMap { id in
            guard let identity = numbers[id]?.identity, identity.serviceId == id else { return nil }
            return identity
        }
    }
    /// Runs after the identities were approved ("Send anyway").
    var confirmed: @MainActor () -> Void
    var cancelled: @MainActor () -> Void
}

@MainActor extension SignalSession {
    /// Runs `send` right away when nobody in the conversation needs approval; otherwise only
    /// after the user confirmed in the dialog (`cancelled` when they did not).
    func afterIdentityReview(conversationId: String, send: @escaping @MainActor () -> Void, cancelled: @escaping @MainActor () -> Void = {}) {
        guard let session = signalSession else { return }
        Task {
            let pending: [String]
            do { pending = try await session.messenger.identitiesNeedingApproval(conversationId: conversationId) } catch {
                // Not knowing is no reason to skip the question: the store still decides.
                Self.trace("identity check failed: \(error)")
                pending = []
            }
            guard signalSession?.messenger === session.messenger else { cancelled(); return }
            if pending.isEmpty { send() } else { await review(pending, confirmed: send, cancelled: cancelled) }
        }
    }

    /// Opens the dialog for `serviceIds` (merging into an open one for the same people).
    func review(_ serviceIds: [String], confirmed: @escaping @MainActor () -> Void, cancelled: @escaping @MainActor () -> Void = {}) async {
        guard let session = signalSession, !serviceIds.isEmpty else { return }
        if var open = identityReview, open.owner === session.messenger, Set(open.serviceIds) == Set(serviceIds) {
            let (first, firstCancel) = (open.confirmed, open.cancelled)
            open.confirmed = { first(); confirmed() }
            open.cancelled = { firstCancel(); cancelled() }
            identityReview = open
            return
        }
        await prepareKeyTransparency(serviceIds)
        var numbers: [String: SignalCore.SafetyNumber] = [:]
        for id in serviceIds where numbers[id] == nil {
            if let n = try? await session.messenger.safetyNumber(with: id) {
                numbers[id] = n
            }
        }
        guard signalSession?.messenger === session.messenger else { cancelled(); return }
        let contacts = serviceIds.map { id in
            let info = self.contacts[id]
            return SafetyNumberChangeContact(id: id, title: info?.title ?? id, color: info?.color ?? "A200", avatar: avatarImage(info?.avatar),
                                             hasName: info != nil, serviceId: id)
        }
        identityReview = IdentityReview(owner: session.messenger, contacts: contacts, numbers: numbers,
                                        serviceIds: serviceIds, confirmed: confirmed, cancelled: cancelled)
    }

    /// "Send anyway": approve exactly the displayed keys, then let the waiting sends go.
    func confirmIdentityReview(_ id: UUID) {
        guard let review = identityReview, review.id == id else { return }
        identityReview = nil
        guard signalSession?.messenger === review.owner else { review.cancelled(); return }
        Task {
            do {
                let identities = review.identities
                guard identities.count == review.serviceIds.count else { throw IdentityReviewError.identityChanged }
                try await review.owner.approveIdentities(identities)
                guard signalSession?.messenger === review.owner else { review.cancelled(); return }
                review.confirmed()
            } catch IdentityReviewError.identityChanged {
                guard signalSession?.messenger === review.owner else { review.cancelled(); return }
                await self.review(review.serviceIds, confirmed: review.confirmed, cancelled: review.cancelled)
            } catch {
                Self.trace("identity approval failed: \(error)")
                review.cancelled()
            }
        }
    }

    func cancelIdentityReview(_ id: UUID) {
        guard let review = identityReview, review.id == id else { return }
        identityReview = nil
        review.cancelled()
    }

    /// Sends that stopped inside SignalCore for an untrusted identity (forwards, voice notes,
    /// retries, reactions…): ask, and on "Send anyway" retry the message that failed.
    func observeIdentityStops(_ session: SignalClient.Session) -> Task<Void, Never> {
        Task { [weak self] in
            for await stop in session.messenger.identityStops {
                Self.trace("send stopped: \(stop.serviceIds.count) identities need approval")
                await self?.review(stop.serviceIds, confirmed: { [weak self] in
                    if let id = stop.messageId { self?.retrySend(id) }
                })
            }
        }
    }
}

struct IdentityReviewDialog: View {
    @Bindable var session: SignalSession
    let review: IdentityReview

    var body: some View {
        AxoBaseDialog.Host {
            SafetyNumberChangeDialog(sections: [SafetyNumberChangeSection(contacts: review.contacts)],
                                     onCancel: { session.cancelIdentityReview(review.id) },
                                     onConfirm: { session.confirmIdentityReview(review.id) }) { contactId, onClose in
                SafetyNumberViewer(contactTitle: review.contacts.first { $0.id == contactId }?.title ?? contactId, isVerified: false,
                                   safetyNumber: review.numbers[contactId]?.display, verificationDisabled: true,
                                   keyTransparencyStatus: session.keyTransparencyStatus[contactId] ?? .unavailable,
                                   isKeyTransparencyEnabled: session.keyTransparencyEnabled,
                                   checkKeyTransparency: { session.checkKeyTransparency(contactId) }, onClose: onClose)
            }
        }
    }
}

/// One contact's safety number, opened from the "safety number changed" notice.
private extension SignalCore.SafetyNumber {
    var display: SignalUI.SafetyNumber { .init(numberBlocks: numberBlocks, qrData: Array(qrData)) }
}

struct SafetyNumberSheet {
    let id = UUID()
    let owner: Messenger
    let serviceId: String
    let title: String
    let number: SignalCore.SafetyNumber?
    var isVerified: Bool
}

@MainActor extension SignalSession {
    /// `toggleSafetyNumberModal`
    func showSafetyNumber(_ serviceId: String?) {
        guard let serviceId, let session = signalSession else { return }
        let title = contactTitle(serviceId)
        Task {
            await prepareKeyTransparency([serviceId])
            let review = try? await session.messenger.safetyNumberReview(with: serviceId)
            guard signalSession?.messenger === session.messenger else { return }
            safetyNumberSheet = SafetyNumberSheet(owner: session.messenger, serviceId: serviceId, title: title,
                                                  number: review?.number, isVerified: review?.verified ?? false)
        }
    }

    /// `isKeyTransparencyEnabled` and `isKeyTransparencyAvailable` (we have their number) before
    /// a safety number is shown: each contact's check starts idle, or unavailable.
    func prepareKeyTransparency(_ serviceIds: [String]) async {
        guard let session = signalSession else { return }
        keyTransparencyEnabled = (try? await session.keyTransparency.isAvailable()) ?? false
        for id in serviceIds where keyTransparencyStatus[id] != .running {
            keyTransparencyStatus[id] = (try? await session.keyTransparency.isCheckable(contact: id)) == true ? .idle : .unavailable
        }
    }

    /// `checkKeyTransparency` ("Verify automatically"): their ACI, key and number against the log.
    func checkKeyTransparency(_ serviceId: String) {
        guard keyTransparencyEnabled, let status = keyTransparencyStatus[serviceId], status != .unavailable, status != .running,
              let session = signalSession else { return }
        keyTransparencyStatus[serviceId] = .running
        Task {
            do {
                try await session.keyTransparency.check(contact: serviceId)
                keyTransparencyStatus[serviceId] = .ok
            } catch {
                Self.trace("key transparency check failed: \(error)")
                keyTransparencyStatus[serviceId] = .fail
            }
        }
    }

    /// `toggleVerified`: marks the key on record as verified, or back to the default state.
    func toggleVerified(_ id: UUID) {
        guard let sheet = safetyNumberSheet, sheet.id == id, let identity = sheet.number?.identity,
              sheet.serviceId == identity.serviceId, signalSession?.messenger === sheet.owner else { return }
        Task {
            do {
                try await sheet.owner.setVerified(identity, !sheet.isVerified)
                if safetyNumberSheet?.id == id { safetyNumberSheet?.isVerified = !sheet.isVerified }
            } catch IdentityReviewError.identityChanged {
                if safetyNumberSheet?.id == id && signalSession?.messenger === sheet.owner { showSafetyNumber(sheet.serviceId) }
            } catch {
                Self.trace("verification change failed: \(error)")
            }
        }
    }
}

struct SafetyNumberSheetDialog: View {
    @Bindable var session: SignalSession
    let sheet: SafetyNumberSheet
    let i18n: Localizer

    var body: some View {
        AxoBaseDialog.Host {
            AxoDialog.Content(size: .md, hasFooter: false) {
                AxoDialog.Header {
                    AxoDialog.Title(i18n("icu:SafetyNumberModal__title"))
                    AxoDialog.Close { session.safetyNumberSheet = nil }
                }
                AxoDialog.Body(maxHeight: 560) {
                    SafetyNumberViewer(contactTitle: sheet.title, isVerified: sheet.isVerified, safetyNumber: sheet.number?.display,
                                       verificationDisabled: sheet.number == nil,
                                       keyTransparencyStatus: session.keyTransparencyStatus[sheet.serviceId] ?? .unavailable,
                                       isKeyTransparencyEnabled: session.keyTransparencyEnabled, toggleVerified: { session.toggleVerified(sheet.id) },
                                       checkKeyTransparency: { session.checkKeyTransparency(sheet.serviceId) },
                                       onClose: { session.safetyNumberSheet = nil })
                }
            }
        }
    }
}
