import Foundation
import OSLog
import SwiftData

enum PublishDeferralReason: Equatable, Sendable {
    case offline
    case backendUnavailable
    /// Kill switch on: kept in the queue without using up retry attempts.
    case servicePaused
}

enum PublishOutcome: Equatable, Sendable {
    case published(PostPublishReceipt)
    case queued(PublishDeferralReason)
    case rejected(String)
}

@MainActor
protocol PublishPostUseCase: Sendable {
    /// `onPersisted` runs once the intent is safely on disk, before the network call: the editor
    /// may close there, since the queue now owns the post whatever the call returns.
    func submit(_ post: LociPost, attemptRemote: Bool, modelContext: ModelContext,
                onPersisted: () -> Void) async throws -> PublishOutcome
}

extension PublishPostUseCase {
    func submit(_ post: LociPost, attemptRemote: Bool, modelContext: ModelContext) async throws -> PublishOutcome {
        try await submit(post, attemptRemote: attemptRemote, modelContext: modelContext, onPersisted: {})
    }
}

@MainActor
final class PublishPostCoordinator: PublishPostUseCase {
    private let postRepository: any PostRepository
    private let logger = Logger(subsystem: "com.khankartal.lociar", category: "publish")

    init(postRepository: any PostRepository) { self.postRepository = postRepository }

    func submit(_ post: LociPost, attemptRemote: Bool, modelContext: ModelContext,
                onPersisted: () -> Void) async throws -> PublishOutcome {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let payload = try encoder.encode(post)

        let postID = post.id
        let draftDescriptor = FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.id == postID })
        let existingDraft = try modelContext.fetch(draftDescriptor).first
        if let draft = existingDraft {
            draft.ownerID = post.creatorID
            draft.payload = payload
            draft.updatedAt = Date()
        } else {
            modelContext.insert(DraftRecord(id: postID, ownerID: post.creatorID, payload: payload))
        }

        let queueDescriptor = FetchDescriptor<SyncQueueRecord>(predicate: #Predicate { $0.id == postID })
        let queue: SyncQueueRecord
        let existingQueue = try modelContext.fetch(queueDescriptor).first
        // Only a post with no local draft and no queue record has certainly never reached the server.
        let mayAlreadyExist = existingDraft != nil || existingQueue != nil
        if let existing = existingQueue {
            existing.ownerID = post.creatorID
            existing.operation = "publish_post"
            existing.payload = payload
            existing.attemptCount = 0
            existing.deadLetterReason = nil
            existing.lastErrorMessage = nil
            existing.nextAttemptAt = Date()
            queue = existing
        } else {
            queue = SyncQueueRecord(id: postID, ownerID: post.creatorID, operation: "publish_post", payload: payload)
            modelContext.insert(queue)
        }
        if attemptRemote {
            // This call publishes right now; keep the 15 s background sync loop from picking the
            // same record up concurrently (double upload, then both paths deleting the record).
            queue.nextAttemptAt = Date().addingTimeInterval(RetryPolicy.inFlightLease)
        }
        try modelContext.save()
        logger.info("Publish intent persisted post=\(postID.uuidString, privacy: .public)")

        guard attemptRemote else {
            logger.info("Publish queued post=\(postID.uuidString, privacy: .public) reason=offline")
            return .queued(.offline)
        }
        onPersisted()
        SyncQueueProcessor.foregroundInFlight.insert(postID)
        defer { SyncQueueProcessor.foregroundInFlight.remove(postID) }
        do {
            let receipt = try await postRepository.publish(post, mayAlreadyExist: mayAlreadyExist)
            await MediaAssetStore.removeLocalAssets(in: post)
            removePersistedWork(postID: postID, modelContext: modelContext)
            // `queue` may already be gone if a forced sync finished first; don't touch it below.
            try modelContext.save()
            logger.info("Publish committed post=\(postID.uuidString, privacy: .public)")
            return .published(receipt)
        } catch let error as PostPublishError {
            let message = error.localizedDescription
            // A forced background sync may have finished (and deleted the record) while this call
            // was in flight; never write to a deleted model. Local assets stay for an edited retry.
            guard !queue.isDeleted else { return .rejected(message) }
            queue.attemptCount = RetryPolicy.maximumAttempts
            queue.deadLetterReason = message
            queue.lastErrorMessage = message
            try modelContext.save()
            logger.error("Publish rejected post=\(postID.uuidString, privacy: .public) error=\(message, privacy: .public)")
            return .rejected(message)
        } catch BackendTransientError.servicePaused {
            guard !queue.isDeleted else { return .queued(.servicePaused) }
            queue.nextAttemptAt = Date().addingTimeInterval(RetryPolicy.servicePausedDelay)
            queue.lastErrorMessage = BackendTransientError.servicePaused.localizedDescription
            try modelContext.save()
            logger.info("Publish paused post=\(postID.uuidString, privacy: .public)")
            return .queued(.servicePaused)
        } catch is CancellationError {
            // Task cancellation (navigation away, backgrounding, etc.) should preserve
            // queue state without incrementing attemptCount or dead-lettering.
            guard !queue.isDeleted else { return .queued(.backendUnavailable) }
            queue.nextAttemptAt = Date()
            do {
                try modelContext.save()
            } catch {
                logger.error("Failed to save cancellation state post=\(postID.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            }
            logger.info("Publish cancelled by caller post=\(postID.uuidString, privacy: .public)")
            return .queued(.backendUnavailable)
        } catch {
            guard !queue.isDeleted else { return .queued(.backendUnavailable) }
            queue.attemptCount += 1
            queue.nextAttemptAt = Date().addingTimeInterval(RetryPolicy.delay(afterAttempt: queue.attemptCount))
            if RetryPolicy.shouldDeadLetter(afterAttempt: queue.attemptCount) {
                queue.deadLetterReason = error.localizedDescription
            }
            queue.lastErrorMessage = error.localizedDescription
            try modelContext.save()
            logger.error("Publish deferred post=\(postID.uuidString, privacy: .public) attempt=\(queue.attemptCount) error=\(error.localizedDescription, privacy: .public)")
            return .queued(.backendUnavailable)
        }
    }

    private func removePersistedWork(postID: UUID, modelContext: ModelContext) {
        let draftDescriptor = FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.id == postID })
        let queueDescriptor = FetchDescriptor<SyncQueueRecord>(predicate: #Predicate { $0.id == postID })
        do {
            if let draft = try modelContext.fetch(draftDescriptor).first { modelContext.delete(draft) }
        } catch {
            logger.error("Failed to fetch draft for deletion post=\(postID.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
        }
        do {
            if let queue = try modelContext.fetch(queueDescriptor).first { modelContext.delete(queue) }
        } catch {
            logger.error("Failed to fetch queue record for deletion post=\(postID.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
        }
    }
}
