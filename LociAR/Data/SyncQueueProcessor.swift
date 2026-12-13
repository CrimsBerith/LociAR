import Foundation
import OSLog
import SwiftData

enum RetryPolicy {
    static let maximumAttempts = 5
    /// How long a record being published in the foreground is hidden from the background loop.
    static let inFlightLease: TimeInterval = 120
    /// Kill switch on: check again in five minutes.
    static let servicePausedDelay: TimeInterval = 300

    static func delay(afterAttempt attempt: Int) -> TimeInterval {
        min(3_600, pow(2, Double(max(0, attempt))) * 15)
    }

    static func shouldDeadLetter(afterAttempt attempt: Int) -> Bool { attempt >= maximumAttempts }
}

@MainActor
enum SyncQueueProcessor {
    private static var isProcessing = false
    /// Posts the editor is publishing in the foreground right now. The date lease alone can lapse
    /// during a slow media upload, and then this loop would upload the same post a second time.
    static var foregroundInFlight: Set<UUID> = []
    private static let logger = Logger(subsystem: "com.khankartal.lociar", category: "sync")

    /// Compatibility work happens once at launch, not in every 15-second queue poll.
    static func migrateLegacyOwners(in context: ModelContext) throws {
        let descriptor = FetchDescriptor<SyncQueueRecord>(predicate: #Predicate { $0.ownerID == nil })
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        for record in try context.fetch(descriptor) {
            let post = (try? decoder.decode(LociPost.self, from: record.payload))
                ?? (try? FirestoreJSON.decoder().decode(BackendPostRow.self, from: record.payload))?.domainPost()
            if let post { record.ownerID = post.creatorID }
        }
        try context.save()
    }

    static func process(
        modelContext: ModelContext,
        repository: any PostRepository,
        authenticatedUserID: UUID? = nil,
        force: Bool = false
    ) async {
        guard !isProcessing, let authenticatedUserID else { return }
        isProcessing = true
        defer { isProcessing = false }
        let now = Date()
        let owner: UUID? = authenticatedUserID
        // When force-syncing, pick up retryable dead-lettered/deferred records,
        // but never steal active in-flight records currently being published in the foreground.
        var descriptor = force
            ? FetchDescriptor<SyncQueueRecord>(
                // Deferred retries (attemptCount > 0, nextAttemptAt in the future) are included; a
                // foreground in-flight publish holds a lease with attemptCount == 0 and stays excluded.
                predicate: #Predicate {
                    $0.ownerID == owner && ($0.nextAttemptAt <= now || $0.deadLetterReason != nil || $0.attemptCount > 0)
                },
                sortBy: [SortDescriptor(\.nextAttemptAt)]
            )
            : FetchDescriptor<SyncQueueRecord>(
                predicate: #Predicate { $0.ownerID == owner && $0.deadLetterReason == nil && $0.nextAttemptAt <= now },
                sortBy: [SortDescriptor(\.nextAttemptAt)]
            )
        descriptor.fetchLimit = 10
        guard let records = try? modelContext.fetch(descriptor) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for record in records {
            guard !Task.isCancelled else { return }
            if foregroundInFlight.contains(record.id) { continue }
            do {
                if force {
                    // A manual "Şimdi yayınla" gets a fresh retry budget.
                    record.deadLetterReason = nil
                    record.attemptCount = 0
                    record.nextAttemptAt = now
                }
                switch record.operation {
                case "publish_post":
                    let post = try decoder.decode(LociPost.self, from: record.payload)
                    guard post.creatorID == authenticatedUserID else { throw QueueError.creatorMismatch }
                    // Background retries may follow a lost response: always check the server receipt first.
                    _ = try await repository.publish(post, mayAlreadyExist: true)
                    // Once published to backend, unconditionally clean up local draft and queue record
                    // even if the task was cancelled, preventing duplicate publishing on next launch.
                    await MediaAssetStore.removeLocalAssets(in: post)
                    let postID = post.id
                    let draftDescriptor = FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.id == postID })
                    if let draft = try modelContext.fetch(draftDescriptor).first { modelContext.delete(draft) }
                default:
                    throw QueueError.unknownOperation(record.operation)
                }
                logger.info("Sync committed operation=\(record.operation, privacy: .public) id=\(record.id.uuidString, privacy: .public)")
                modelContext.delete(record)
                // Atomic commit per processed record: ensures successful publishing is committed
                // immediately and avoids orphaned local assets or duplicate publishing on task cancellation.
                try? modelContext.save()
            } catch AuthFlowError.notSignedIn {
                try? modelContext.save()
                return // Another account must not consume this owner's retry budget.
            } catch is CancellationError {
                try? modelContext.save()
                return
            } catch BackendTransientError.servicePaused {
                // Paused for everyone: wait without spending an attempt (no dead-lettering).
                record.nextAttemptAt = Date().addingTimeInterval(RetryPolicy.servicePausedDelay)
                record.lastErrorMessage = BackendTransientError.servicePaused.localizedDescription
                logger.info("Sync paused id=\(record.id.uuidString, privacy: .public)")
                try? modelContext.save()
            } catch let error as PostPublishError {
                record.attemptCount = RetryPolicy.maximumAttempts
                record.deadLetterReason = error.localizedDescription
                record.lastErrorMessage = error.localizedDescription
                logger.error("Sync rejected operation=\(record.operation, privacy: .public) id=\(record.id.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                try? modelContext.save()
            } catch {
                record.attemptCount += 1
                if RetryPolicy.shouldDeadLetter(afterAttempt: record.attemptCount) {
                    record.deadLetterReason = error.localizedDescription
                } else {
                    record.nextAttemptAt = Date().addingTimeInterval(RetryPolicy.delay(afterAttempt: record.attemptCount))
                }
                record.lastErrorMessage = error.localizedDescription
                logger.error("Sync deferred operation=\(record.operation, privacy: .public) id=\(record.id.uuidString, privacy: .public) attempt=\(record.attemptCount) error=\(error.localizedDescription, privacy: .public)")
                try? modelContext.save()
            }
        }
        try? modelContext.save()
    }

    private enum QueueError: LocalizedError {
        case unknownOperation(String)
        case creatorMismatch
        var errorDescription: String? {
            switch self {
            case .unknownOperation(let operation): String(localized: "Bilinmeyen sync işlemi: \(operation)")
            case .creatorMismatch: String(localized: "Bu sıradaki post farklı bir hesaba ait.")
            }
        }
    }
}
