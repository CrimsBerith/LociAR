import Foundation
import OSLog
import Observation

/// Saves a freshly placed pin so other people can find it again, the same way on every screen
/// (Paylaş tab, map "Yeni yüzey", "Önüme yerleştir"):
///
/// 1. geo-tag the pin with ARCore Geospatial when Earth is localized,
/// 2. host it as a Google Cloud Anchor (waits, cancellably, until ARCore has seen the surface),
/// 3. otherwise fall back to the ARKit world map.
///
/// Approximate (free-space) pins and local preview sessions need no persistence.
@MainActor
enum PinCommitCoordinator {
    enum Outcome: Equatable {
        /// The engine's current anchor now carries geo-tag / persistence; use it for the post.
        case committed
        /// Neither a Cloud Anchor nor the world map could be saved.
        case worldMapFailed(String)
        /// The task was cancelled (screen closed, tab changed).
        case cancelled
    }

    /// How long the background save waits for ARCore to see the surface well enough to host. The
    /// editor covers the camera by then, so a longer wait rarely helps; the world map covers it.
    static let hostingQualityWait: Duration = .seconds(3)
    /// How long the camera screen keeps scanning after the pin before "İçerik ekle" opens anyway.
    static let scanGateWait: Duration = .seconds(5)

    private static let logger = Logger(subsystem: "com.khankartal.lociar", category: "pin-commit")

    /// `status` receives the banner text to show while saving (nil when done).
    static func commit(
        _ anchor: SurfaceAnchor,
        engine: ARPinningEngine,
        arcore: ARCoreService,
        isOnline: Bool,
        isLocalPreview: Bool,
        status: (String?) -> Void
    ) async -> Outcome {
        guard anchor.pinQuality.isPhysicalSurface, !isLocalPreview else { return .committed }
        if anchor.persistence != nil { return .committed }
        defer { status(nil) }

        // Geo-tag the pin precisely when ARCore Geospatial is localized (outdoors, VPS coverage).
        if let transform = engine.currentPinTransform, let geospatial = arcore.geospatialPose(for: transform) {
            engine.attachGeospatial(geospatial)
        }

        // 1) Google Cloud Anchor: exact surface for every viewer, no world-map upload.
        if isOnline, let persistence = await hostCloudAnchor(for: anchor, engine: engine, arcore: arcore, status: status) {
            // The engine's pin changed while hosting ("Tekrar tara", approximate fallback): the
            // persistence belongs to the old surface, so do not attach it to the new pin.
            guard engine.currentAnchor?.id == anchor.id else { return .cancelled }
            engine.attachPersistence(persistence)
            return .committed
        }
        if Task.isCancelled { return .cancelled }
        guard engine.currentAnchor?.id == anchor.id else { return .cancelled }

        // 2) Fallback: ARKit world map (offline, no token, or hosting failed).
        status(String(localized: "Yüzey kaydı hazırlanıyor…"))
        do {
            let package = try await engine.saveWorldMap()
            if Task.isCancelled || engine.currentAnchor?.id != anchor.id { return .cancelled }
            engine.attachPersistence(package.persistence)
            return .committed
        } catch {
            if Task.isCancelled { return .cancelled }
            logger.error("world_map_save_failed: \(error.localizedDescription, privacy: .public)")
            return .worldMapFailed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Hosts the pin as a Cloud Anchor. Returns nil to fall back to the world map.
    private static func hostCloudAnchor(
        for anchor: SurfaceAnchor,
        engine: ARPinningEngine,
        arcore: ARCoreService,
        status: (String?) -> Void
    ) async -> WorldLockPersistence? {
        guard arcore.isUsable else { return nil }
        status(String(localized: "Google AR hazırlanıyor…"))
        guard await arcore.waitUntilReady(), let arAnchor = engine.currentPinARAnchor() else { return nil }

        func sufficient() -> Bool {
            guard let camera = engine.currentCameraTransform else { return false }
            return arcore.isHostingQualitySufficient(cameraTransform: camera)
        }
        let deadline = ContinuousClock.now + hostingQualityWait
        while !sufficient(), ContinuousClock.now < deadline {
            status(String(localized: "Telefonu yüzeyin etrafında yavaşça gezdir…"))
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return nil }
        }
        guard sufficient() else { return nil }

        status(String(localized: "Yüzey Google AR'a kaydediliyor…"))
        guard let cloudAnchorId = await arcore.hostCloudAnchor(arAnchor), !Task.isCancelled else { return nil }
        var persistence = WorldLockPersistence(originalNativeAnchorId: engine.currentAnchor?.id ?? anchor.id, hostedAt: Date())
        persistence.kind = .arcoreCloudAnchor
        persistence.cloudAnchorId = cloudAnchorId
        persistence.expiresAt = Calendar.current.date(byAdding: .day, value: ARCoreService.cloudAnchorTTLDays, to: Date())
        return persistence
    }
}

/// Saves one pin in the background (Geospatial tag, Cloud Anchor, world-map fallback; see
/// `PinCommitCoordinator`) while the author writes the post, so "İçerik ekle" opens the editor at
/// once. Publishing waits for `result()`; the editor shows `statusText` meanwhile.
@MainActor
@Observable
final class PinCommitSession {
    enum Phase: Equatable {
        case saving(String?)
        case committed
        /// Neither a Cloud Anchor nor the world map could be saved (the reason, possibly empty).
        case failed(String)
        /// Cancelled, or the engine's pin changed before the save finished.
        case cancelled
    }

    let anchorID: UUID
    private(set) var phase: Phase = .saving(nil)
    /// The engine's pin after a successful save: it carries the geo-tag and persistence.
    private(set) var committedAnchor: SurfaceAnchor?
    @ObservationIgnored private var task: Task<Void, Never>?

    private init(anchorID: UUID) {
        self.anchorID = anchorID
    }

    /// Starts saving `anchor` right away.
    static func start(
        _ anchor: SurfaceAnchor,
        engine: ARPinningEngine,
        arcore: ARCoreService,
        isOnline: Bool,
        isLocalPreview: Bool
    ) -> PinCommitSession {
        let session = PinCommitSession(anchorID: anchor.id)
        session.task = Task { @MainActor in
            let outcome = await PinCommitCoordinator.commit(
                anchor, engine: engine, arcore: arcore, isOnline: isOnline, isLocalPreview: isLocalPreview,
                status: { session.statusChanged($0) }
            )
            let saved = engine.currentAnchor?.id == anchor.id ? engine.currentAnchor : nil
            session.finish(outcome, anchor: saved ?? anchor)
        }
        return session
    }

    var isSaving: Bool {
        if case .saving = phase { return true }
        return false
    }

    /// Progress text from the coordinator while saving ("Yüzey Google AR'a kaydediliyor…"), else nil.
    var statusText: String? {
        if case let .saving(text) = phase { return text }
        return nil
    }

    func cancel() {
        task?.cancel()
        if isSaving { phase = .cancelled }
    }

    /// Waits for the save to end and returns how it ended.
    func result() async -> Phase {
        await task?.value
        return phase
    }

    private func statusChanged(_ text: String?) {
        guard isSaving else { return }
        phase = .saving(text)
    }

    private func finish(_ outcome: PinCommitCoordinator.Outcome, anchor: SurfaceAnchor) {
        guard isSaving else { return }
        switch outcome {
        case .committed:
            committedAnchor = anchor
            phase = .committed
        case .worldMapFailed(let reason):
            phase = .failed(reason)
        case .cancelled:
            phase = .cancelled
        }
    }
}

@MainActor
extension PinCommitCoordinator {
    /// True when saving needs no more scanning: ARCore has seen the surface well enough to host a
    /// Cloud Anchor, or the save will not use one (ARCore off or not running, offline, preview).
    static func hostingQualityReady(engine: ARPinningEngine, arcore: ARCoreService, isOnline: Bool, isLocalPreview: Bool) -> Bool {
        guard arcore.isUsable, isOnline, !isLocalPreview, case .running = arcore.availability else { return true }
        guard arcore.isReadyForCloudAnchors, let camera = engine.currentCameraTransform else { return false }
        return arcore.isHostingQualitySufficient(cameraTransform: camera)
    }

    /// Keeps the scan on the camera until `hostingQualityReady` holds, so the save after
    /// "İçerik ekle" runs while the author writes. Gives up after `scanGateWait` (the save then
    /// falls back to the world map). `progress` gets the share of that time used, 0...1.
    /// Returns false only when cancelled.
    static func waitForHostingQuality(
        engine: ARPinningEngine, arcore: ARCoreService, isOnline: Bool, isLocalPreview: Bool,
        progress: (Double) -> Void = { _ in }
    ) async -> Bool {
        let start = ContinuousClock.now
        let deadline = start + scanGateWait
        while !Task.isCancelled {
            let now = ContinuousClock.now
            if hostingQualityReady(engine: engine, arcore: arcore, isOnline: isOnline, isLocalPreview: isLocalPreview)
                || now >= deadline {
                progress(1)
                return true
            }
            progress(min(1, (now - start) / scanGateWait))
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return false }
        }
        return false
    }
}
