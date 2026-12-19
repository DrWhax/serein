// View-once media (upstream `isTapToView`, Message `#handleOpen` and showLightboxForViewOnceMedia):
// the timeline shows only the tap-to-view row. Opening it reads and decodes the media into memory
// first (upstream copies the file to a temporary one), then erases the message everywhere
// (`Messenger.openViewOnce`: the attachments go, our other devices and the sender are told), and
// shows it in the Lightbox's view-once mode (no save, forward or browsing; videos loop). Closing
// drops it.

import Foundation
import GRDB
import SignalCore
import SignalI18n
import SignalUI
import SwiftUI

/// The view-once media on screen, held in memory only.
struct ViewOnceViewer {
    let id = UUID()
    var messageId: String
    var image: RGBAImage?
    var player: VideoPlaybackEngine?
    var isGIF = false
    var authorTitle: String
    var authorColor: String
    var timestamp: Date
}

@MainActor extension SignalSession {
    /// `#handleOpen` for view-once media.
    func openTapToView(_ m: TimelineMessage) {
        if m.direction == .outgoing { return toast = .tapToViewExpiredOutgoing }
        if m.isViewed { return toast = .tapToViewExpiredIncoming }
        // Erased elsewhere, or broken: the row's "Learn more" is all there is.
        guard m.isViewOnce, !m.isDeleted, !m.isErased, let a = m.attachments.first?.attachment else { return }
        if !a.isDownloaded {
            if a.pending == true { cancelDownloads(m) } else { downloadAttachments(m) }
            return
        }
        guard case .ready = phase, viewOnceViewer == nil, viewOnceOpening == nil,
              let session = signalSession, let path = a.path,
              mediaIsAvailable(path: path, messageId: m.id) else { return }
        let store = session.attachmentStore, media = media
        let author = contactTitle(m.author), color = contactColor(m.author), sentAt = Date(milliseconds: m.sentAt)
        startViewOnce(messageId: m.id, database: session.messenger.database, decode: { [self] in
            var viewer = ViewOnceViewer(messageId: m.id, authorTitle: author, authorColor: color, timestamp: sentAt)
            if AttachmentPolicy.isVideo(a.contentType) {
                // The decode session holds the bytes: the file can go.
                guard let (player, _) = try? await makeVideoPlayer(a) else { Self.trace("view-once: video failed"); return nil }
                viewer.player = player
                viewer.isGIF = (a.flags ?? 0) & 8 != 0
            } else {
                guard let bytes = try? await Task.detached(operation: { try store.plaintext(of: a) }).value ?? nil,
                      !Task.isCancelled,
                      let image = await Self.decodeForDisplay(bytes, media: media, maxDimension: Self.lightboxMaxDimension,
                                                              animated: Self.mayAnimate(a.contentType))
                else { Self.trace("view-once: image failed"); return nil }
                viewer.image = image
            }
            return viewer
        }, consume: { [self] () async throws -> Messenger.ViewOnceGrant? in
            guard signalSession?.messenger === session.messenger else { return nil }
            return try await session.messenger.openViewOnce(m)
        }, authorize: { [self] grant in
            guard signalSession?.messenger === session.messenger else { return false }
            return try session.messenger.takeViewOncePresentation(grant, messageId: m.id)
        })
    }

    /// One in-flight operation. Keep the final authorization and installation
    /// together on the main actor, with no suspension between them.
    @discardableResult
    func startViewOnce<Grant: Sendable>(messageId: String, database: SignalDatabase? = nil,
        decode: @escaping @MainActor () async -> ViewOnceViewer?,
        consume: @escaping @MainActor () async throws -> Grant?,
        authorize: @escaping @MainActor (Grant) throws -> Bool) -> Task<Void, Never>? {
        guard viewOnceViewer == nil, viewOnceOpening == nil else { return nil }
        let id = UUID()
        let task = Task { @MainActor in
            defer { if viewOnceOpening?.id == id { viewOnceOpening = nil } }
            guard !Task.isCancelled, viewOnceOpening?.id == id, let viewer = await decode() else { return }
            do {
                guard viewer.messageId == messageId, !Task.isCancelled, viewOnceOpening?.id == id,
                      let grant = try await consume(),
                      !Task.isCancelled, viewOnceOpening?.id == id, viewOnceViewer == nil,
                      try authorize(grant) else {
                    await viewer.player?.unload()
                    return
                }
            } catch {
                Self.trace("view-once: open failed")
                await viewer.player?.unload()
                return
            }
            viewOnceViewer = viewer
            if let database { observeViewOnceRemoval(viewer, database: database) }
            if let player = viewer.player {
                player.isLooping = true
                await player.play()
            }
        }
        viewOnceOpening = (id, task)
        return task
    }

    /// The attachment is already gone. Watch the surviving message row rather
    /// than the media availability list, which intentionally excludes this item.
    private func observeViewOnceRemoval(_ viewer: ViewOnceViewer, database: SignalDatabase) {
        let id = viewer.id, message = viewer.messageId
        let present = database.observe { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM messages WHERE id = ?
                    AND json ->> '$.isViewOnce' = 1 AND json ->> '$.isErased' = 1
                    AND COALESCE(json ->> '$.deletedForEveryone', 0) = 0)
                """, arguments: [message]) ?? false
        }
        viewOnceRemovalTask?.cancel()
        viewOnceRemovalTask = Task { [weak self] in
            do {
                for try await exists in present {
                    if !exists { break }
                }
            } catch { Self.trace("view-once: message observation ended") }
            guard !Task.isCancelled, self?.viewOnceViewer?.id == id else { return }
            self?.closeViewOnce()
        }
    }

    func closeViewOnce() {
        viewOnceOpening?.task.cancel()
        viewOnceOpening = nil
        viewOnceRemovalTask?.cancel()
        viewOnceRemovalTask = nil
        if let player = viewOnceViewer?.player { Task { await player.unload() } }
        viewOnceViewer = nil
    }
}

/// The Lightbox in view-once mode.
struct ViewOnceLightbox: View {
    @Bindable var session: SignalSession
    let i18n: Localizer

    var body: some View {
        if let v = session.viewOnceViewer {
            let item = v.player != nil
                ? LightboxMediaItem(kind: .video, player: v.player, isGIF: v.isGIF)
                : LightboxMediaItem(kind: .image, image: v.image)
            Lightbox(media: [item], isViewOnce: true,
                     header: LightboxHeaderInfo(title: v.authorTitle, color: v.authorColor, timestamp: v.timestamp.formatted(date: .abbreviated, time: .shortened)),
                     closeLightbox: { if session.viewOnceViewer?.id == v.id { session.closeViewOnce() } })
        }
    }
}
