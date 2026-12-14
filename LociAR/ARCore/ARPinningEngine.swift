@preconcurrency import ARKit
@preconcurrency import AVFoundation
import CoreVideo
import Foundation
import Observation
import OSLog
import QuartzCore
@preconcurrency import RealityKit
import UIKit

@MainActor
@Observable
final class ARPinningEngine: NSObject {
    nonisolated static let relocalizationTimeoutSeconds = 45
    nonisolated static let approximateDistanceMeters: Float = 0.8
    nonisolated static let candidateSampleMinimumInterval: TimeInterval = 0.06
    nonisolated static let candidateProbeMinimumInterval: TimeInterval = 0.12
    nonisolated static let estimatedStabilityDuration: TimeInterval = 0.2
    nonisolated static let estimatedMaximumPositionDrift: Float = 0.035
    nonisolated static let estimatedMaximumNormalDriftDegrees: Float = 7
    nonisolated static let mappingReadinessTimeoutSeconds: TimeInterval = 15
    nonisolated static let worldMapCaptureMaximumAttempts = 6
    private(set) var state: PinSessionState = .idle
    /// Set when state transitions to `.failed` via a typed `ARPinningError`; nil for free-form failures.
    private(set) var failureReason: ARPinningError?
    private(set) var trackingQuality: TrackingQuality = .unknown
    private(set) var mappingQuality: WorldMappingQuality = .notAvailable
    private(set) var candidateQuality: PinQuality?
    private(set) var currentAnchor: SurfaceAnchor?
    private(set) var statusMessage = String(localized: "AR hazır değil.")
    private(set) var diagnostics: [PinDiagnosticSnapshot] = []
    private(set) var isRelocalizedContentVisible = false
    private(set) var cameraPitchDegrees: Double = 0
    private(set) var cameraYawDegrees: Double?
    private(set) var rawFeaturePointCount = 0
    private(set) var planeAnchorCount = 0
    private(set) var meshAnchorCount = 0

    private(set) var hasRecentCameraFrame = false
    /// The camera delivers frames, but they have been black for several seconds (covered lens,
    /// no light or a failed sensor). Views explain it instead of showing an unexplained black screen.
    private(set) var isCameraFeedDark = false
    private(set) var renderedPostID: UUID?
    @ObservationIgnored private var contentRenderGeneration = UUID()

    @ObservationIgnored private(set) var existingARView: ARView?
    /// RealityKit can compile Metal pipelines synchronously. Keep that work out of app startup.
    var arView: ARView {
        if let existingARView { return existingARView }
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.renderOptions = [
            .disableCameraGrain,
            .disableMotionBlur,
            .disableDepthOfField,
            .disableHDR,
            .disableAREnvironmentLighting,
        ]
        view.session.delegate = self
        existingARView = view
        return view
    }
    @ObservationIgnored private var trackedRaycast: ARTrackedRaycast?
    @ObservationIgnored private var raycastThrottler: TrackedRaycastThrottler?
    @ObservationIgnored private var latestEstimatedResult: ARRaycastResult?
    @ObservationIgnored private var candidateSamples: [CandidateSample] = []
    @ObservationIgnored private var lastCandidateProbeDate: Date?
    @ObservationIgnored private var relocalizationTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var relocalizationDeadline: Date?
    @ObservationIgnored private var anchorEntities: [UUID: AnchorEntity] = [:]
    @ObservationIgnored private let geoPoseCapture = GeoPoseCaptureService()
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []
    @ObservationIgnored private let contentRenderer = SpatialContentRenderer()
    @ObservationIgnored private var videoPlayers: [UUID: AVPlayer] = [:]
    /// Keeps GIF videos looping; released together with their players.
    @ObservationIgnored private var gifLoopers: [UUID: AVPlayerLooper] = [:]
    @ObservationIgnored private var activeInitialWorldMap: ARWorldMap?
    @ObservationIgnored private var pausedForThermalPressure = false
    /// AR is paused because the device is too hot (resumes on its own when it cools down).
    var isPausedForThermalPressure: Bool { state == .interrupted && pausedForThermalPressure }
    @ObservationIgnored private var compassWorldAlignment = false
    @ObservationIgnored private var lastFrameReceivedAt: Date?
    @ObservationIgnored private var sessionGeneration = UUID()
    /// Watches for a feed that stops without an ARKit interruption or failure callback.
    @ObservationIgnored private var frameWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var cameraFeedExpectedSince: Date?
    @ObservationIgnored private var cameraRecoveryAttempts = 0
    @ObservationIgnored private var lastFrameWatchdogTickAt: Date?
    /// One automatic restart per session after a recoverable ARKit failure.
    @ObservationIgnored private var didAutoRestartAfterFailure = false
    @ObservationIgnored private var darkFeedDetector = DarkCameraFeedDetector()
    @ObservationIgnored private var lastLumaSampleAt = Date.distantPast
    @ObservationIgnored private var cameraOwnerGeneration = UUID()
    @ObservationIgnored private var lastFrameCountersAt = Date.distantPast
    @ObservationIgnored private var sessionStartedAt: Date?
    @ObservationIgnored private var physicalPinPlacedAt: Date?
    @ObservationIgnored private var lastFrameDiagnosticAt: Date?
    @ObservationIgnored private var arViewHosts: [WeakARViewHost] = []
    @ObservationIgnored private let logger = Logger(subsystem: "com.khankartal.lociar", category: "ARPinning")

#if DEBUG
    @ObservationIgnored private var cameraDiagnosticSampledAt: Date?
    @ObservationIgnored private var cachedCameraRenderDiagnostic = ""
#endif

    private struct CandidateSample {
        var date: Date
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
    }

    var mappingDiagnosticSummary: String {
        let tracking = switch trackingQuality {
        case .unknown: "bilinmiyor"
        case .limited: String(localized: "sınırlı")
        case .normal: "normal"
        case .unavailable: String(localized: "kullanılamıyor")
        }
        let mapping = switch mappingQuality {
        case .notAvailable: String(localized: "başlamadı")
        case .limited: String(localized: "sınırlı")
        case .extending: String(localized: "genişliyor")
        case .mapped: String(localized: "hazır")
        }
        let summary = String(localized: "Takip \(tracking) · Harita \(mapping) · \(rawFeaturePointCount) özellik · \(planeAnchorCount) düzlem · \(meshAnchorCount) mesh")
#if DEBUG
        return summary + "\n" + cameraRenderDiagnostic
#else
        return summary
#endif
    }

#if DEBUG
    /// Read only when diagnostics are requested; never saves or retains camera image data.
    /// Coarse sensor brightness distinguishes a dark input from an unmounted camera view.
    private var cameraRenderDiagnostic: String {
        let now = Date()
        if let sampledAt = cameraDiagnosticSampledAt, now.timeIntervalSince(sampledAt) < 1 {
            return cachedCameraRenderDiagnostic
        }
        cameraDiagnosticSampledAt = now
        guard let view = existingARView else {
            cachedCameraRenderDiagnostic = "camera view=none"
            return cachedCameraRenderDiagnostic
        }
        let hosts = arViewHosts.compactMap(\.view)
        let attached = hosts.filter { $0.window != nil }
        let owner = hosts.firstIndex(where: { $0 === view.superview }).map(String.init) ?? "none"
        let preferred = hosts.lastIndex(where: { $0.window != nil }).map(String.init) ?? "none"
        var hidden = false
        var ancestor: UIView? = view
        while let current = ancestor {
            hidden = hidden || current.isHidden || current.alpha <= 0.01
            ancestor = current.superview
        }
        let bounds = "\(Int(view.bounds.width.rounded()))x\(Int(view.bounds.height.rounded()))"
        let hostBounds = view.superview.map { "\(Int($0.bounds.width.rounded()))x\(Int($0.bounds.height.rounded()))" } ?? "none"
        var luma = "none"
        if let buffer = view.session.currentFrame?.capturedImage, let value = ARCameraHealth.averageLuma(buffer) {
            luma = String(value)
        }
        cachedCameraRenderDiagnostic = "camera view=\(bounds) host=\(hostBounds) window=\(view.window != nil ? 1 : 0) hidden=\(hidden ? 1 : 0) owner=\(owner)/\(preferred) hosts=\(hosts.count)/\(attached.count) luma=\(luma)"
        return cachedCameraRenderDiagnostic
    }
#endif

    /// Same counters for logs and exported diagnostics: language-independent, so support can search them.
    var mappingDiagnosticLog: String {
        "tracking=\(trackingQuality.rawValue) mapping=\(mappingQuality.rawValue) features=\(rawFeaturePointCount) planes=\(planeAnchorCount) meshes=\(meshAnchorCount)"
    }

    /// Receives every ARKit frame on the main actor (wired to ARCoreService by AppContainer).
    @ObservationIgnored var frameSink: (@MainActor (ARFrame) -> Void)?

    override init() {
        super.init()
        observeLifecycle()
    }

    deinit {
        trackedRaycast?.stopTracking()
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
    }

    @discardableResult
    func requestCameraAndStart() async -> UUID? {
        guard !Task.isCancelled else { return nil }
        let requestGeneration = sessionGeneration
        if UITestFixtures.cameraPermissionDenied {
            transition(to: .failed, error: .cameraDenied)
            return nil
        }
#if targetEnvironment(simulator)
        markSimulatorCameraReady()
        return sessionGeneration
#else
        guard ARWorldTrackingConfiguration.isSupported else {
            transition(to: .failed, error: .unsupported)
            return nil
        }

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            startSession(reset: state == .failed)
        case .notDetermined:
            transition(to: .permissionRequired, message: String(localized: "Yüzey taraması için kamera izni gerekiyor."))
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled, sessionGeneration == requestGeneration else { return nil }
            if allowed { startSession(reset: true) }
            else { transition(to: .failed, error: .cameraDenied) }
        default:
            transition(to: .failed, error: .cameraDenied)
        }
        return state == .failed ? nil : sessionGeneration
#endif
    }

    /// Ensures a previously paused AR view receives a current camera frame.
    /// Used when SwiftUI keeps the AR tab alive while switching tabs.
    func ensureLiveCameraSession(onSessionStarted: ((UUID) -> Void)? = nil) async -> Bool {
        guard !Task.isCancelled else { return false }
        if UITestFixtures.cameraPermissionDenied {
            transition(to: .failed, error: .cameraDenied)
            return false
        }
#if targetEnvironment(simulator)
        cameraOwnerGeneration = UUID()
        markSimulatorCameraReady()
        onSessionStarted?(cameraOwnerGeneration)
        return true
#else
        if let lastFrameReceivedAt,
           Date().timeIntervalSince(lastFrameReceivedAt) < 1 {
            cameraOwnerGeneration = UUID()
            onSessionStarted?(cameraOwnerGeneration)
            return true
        }
        if state != .idle && state != .failed && state != .permissionRequired {
            stopSession()
        }
        lastFrameReceivedAt = nil
        guard let generation = await requestCameraAndStart() else { return false }
        cameraOwnerGeneration = UUID()
        let ownerGeneration = cameraOwnerGeneration
        onSessionStarted?(ownerGeneration)
        if await waitForLiveCameraFrame(generation: generation) {
            return !Task.isCancelled
                && sessionGeneration == generation
                && ownsCameraSession(ownerGeneration)
        }
        guard !Task.isCancelled,
              sessionGeneration == generation,
              ownsCameraSession(ownerGeneration) else { return false }
        // A hot device is paused on purpose and resumes on its own; that is not a camera failure.
        guard !isPausedForThermalPressure else { return false }
        failCameraFeed()
        return false
#endif
    }

    /// Starts a clean placement session and does not return success until the
    /// physical camera has delivered a new frame. This prevents a paused or
    /// stale AR session from presenting a black surface when creating a pin.
    func prepareNewPinSession(compassAligned: Bool = false, onSessionStarted: ((UUID) -> Void)? = nil) async -> Bool {
        guard !Task.isCancelled else { return false }
        let requestGeneration = sessionGeneration
        if UITestFixtures.cameraPermissionDenied {
            transition(to: .failed, error: .cameraDenied)
            return false
        }
#if targetEnvironment(simulator)
        stopSession()
        compassWorldAlignment = compassAligned
        cameraYawDegrees = nil
        activeInitialWorldMap = nil
        clearPlacedAnchors()
        latestEstimatedResult = nil
        candidateSamples.removeAll()
        candidateQuality = nil
        markSimulatorCameraReady()
        onSessionStarted?(cameraOwnerGeneration)
        return true
#else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            transition(to: .permissionRequired, message: String(localized: "Yüzey taraması için kamera izni gerekiyor."))
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled, sessionGeneration == requestGeneration else { return false }
            guard allowed else {
                transition(to: .failed, error: .cameraDenied)
                return false
            }
        default:
            transition(to: .failed, error: .cameraDenied)
            return false
        }

        stopSession()
        compassWorldAlignment = compassAligned
        cameraYawDegrees = nil
        activeInitialWorldMap = nil
        clearPlacedAnchors()
        latestEstimatedResult = nil
        candidateSamples.removeAll()
        candidateQuality = nil
        trackingQuality = .unknown
        mappingQuality = .notAvailable
        lastFrameReceivedAt = nil
        startSession(reset: true)

        let generation = sessionGeneration
        onSessionStarted?(cameraOwnerGeneration)
        if await waitForLiveCameraFrame(generation: generation) { return true }
        guard !Task.isCancelled, sessionGeneration == generation else { return false }
        guard !isPausedForThermalPressure else { return false }
        failCameraFeed()
        return false
#endif
    }

    /// Waits for a live frame. The watchdog decides when the feed has failed (it stops this wait by
    /// moving to `.failed`); the budget here only ends the wait if the watchdog is not running.
    private func waitForLiveCameraFrame(generation: UUID) async -> Bool {
        let polls = Int((ARCameraHealth.firstFrameWaitBudget * 10).rounded(.up))
        for _ in 0..<polls {
            guard !Task.isCancelled, sessionGeneration == generation else { return false }
            // The watchdog already gave up (or the device is too hot): stop waiting.
            if state == .failed || isPausedForThermalPressure { return false }
            if let lastFrameReceivedAt,
               Date().timeIntervalSince(lastFrameReceivedAt) < 1 {
                return true
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        return false
    }

#if targetEnvironment(simulator)
    private func markSimulatorCameraReady(
        message: String = String(localized: "Simülatör kamerası sınırlı. Pin arayüzü açık.")
    ) {
        trackingQuality = .normal
        hasRecentCameraFrame = true
        lastFrameReceivedAt = Date()
        if state == .idle || state == .failed || state == .interrupted || state == .permissionRequired {
            transition(to: .initializing, message: message)
        }
        if state == .initializing {
            transition(to: .scanning, message: message)
        } else if state != .failed {
            statusMessage = message
        }
    }
#endif

    private func stopTrackedRaycast() {
        trackedRaycast?.stopTracking()
        trackedRaycast = nil
        raycastThrottler = nil
    }

    func startSession(reset: Bool = false) {
        sessionGeneration = UUID()
#if targetEnvironment(simulator)
        markSimulatorCameraReady()
        return
#else
        guard ARWorldTrackingConfiguration.isSupported else {
            transition(to: .failed, error: .unsupported)
            return
        }
        hasRecentCameraFrame = false
        lastFrameReceivedAt = nil
        resetDarkFeed()
        guard ARCameraHealth.mayStartSession(thermalState: ProcessInfo.processInfo.thermalState) else {
            // Starting the camera on a critically hot device makes it hotter; the thermal observer
            // starts the session once the device has cooled down.
            stopFrameWatchdog()
            pausedForThermalPressure = true
            transition(to: .interrupted, message: String(localized: "Cihaz sıcaklığı yüksek; AR geçici olarak duraklatıldı."))
            return
        }
        pausedForThermalPressure = false
        transition(to: .initializing, message: String(localized: "Kamera hazırlanıyor…"))
        stopTrackedRaycast()
        let configuration = makeConfiguration()
        let options: ARSession.RunOptions = reset ? [.resetTracking, .removeExistingAnchors] : []
        sessionStartedAt = Date()
        physicalPinPlacedAt = nil
        lastFrameDiagnosticAt = nil
        rawFeaturePointCount = 0
        planeAnchorCount = 0
        meshAnchorCount = 0
        arView.session.run(configuration, options: options)
        startFrameWatchdog()
        beginTrackedRaycastWhenReady()
#endif
    }

    func ownsCameraSession(_ generation: UUID?) -> Bool {
        generation == cameraOwnerGeneration
    }

    /// An explicitly presented AR surface takes over the singleton camera synchronously.
    func claimCameraSession() -> UUID {
        stopSession()
        return cameraOwnerGeneration
    }

    @discardableResult
    func resetCameraSession(ifGenerationMatches generation: UUID?) -> UUID? {
        guard ownsCameraSession(generation) else { return nil }
        return claimCameraSession()
    }

    func stopSession(ifGenerationMatches generation: UUID?) {
        guard ownsCameraSession(generation) else { return }
        stopSession()
    }

    func stopSession() {
        sessionGeneration = UUID()
        cameraOwnerGeneration = UUID()
        stopFrameWatchdog()
        pausedForThermalPressure = false
        didAutoRestartAfterFailure = false
        resetDarkFeed()
        contentRenderGeneration = UUID()
        renderedPostID = nil
        stopTrackedRaycast()
        videoPlayers.values.forEach { $0.pause() }
        videoPlayers.removeAll()
        gifLoopers.removeAll()
        for entity in anchorEntities.values { entity.removeFromParent() }
        anchorEntities.removeAll()
        relocalizationTimeoutTask?.cancel()
        relocalizationTimeoutTask = nil
        relocalizationDeadline = nil
        existingARView?.session.pause()
        activeInitialWorldMap = nil
        lastFrameReceivedAt = nil
        hasRecentCameraFrame = false
        compassWorldAlignment = false
        cameraYawDegrees = nil
        trackingQuality = .unknown
        mappingQuality = .notAvailable
        rawFeaturePointCount = 0
        planeAnchorCount = 0
        meshAnchorCount = 0
        sessionStartedAt = nil
        physicalPinPlacedAt = nil
        lastFrameDiagnosticAt = nil
        candidateQuality = nil
        latestEstimatedResult = nil
        candidateSamples.removeAll()
        transition(to: .idle, message: String(localized: "AR oturumu durduruldu."))
    }

    func restartTracking() {
        let owner = cameraOwnerGeneration
        stopSession()
        cameraOwnerGeneration = owner
        activeInitialWorldMap = nil
        clearPlacedAnchors()
        latestEstimatedResult = nil
        candidateSamples.removeAll()
        startSession(reset: true)
    }

    func registerARViewHost(_ host: UIView) {
        arViewHosts.removeAll { $0.view == nil }
        if !arViewHosts.contains(where: { $0.view === host }) {
            arViewHosts.append(WeakARViewHost(host))
        }
        activateARViewHost(host)
    }

    /// Window attachment, rather than every SwiftUI update, establishes foreground priority.
    /// A still-mounted view underneath a sheet must not reclaim the shared camera view.
    func arViewHostDidMoveToWindow(_ host: UIView) {
        if host.window != nil {
            arViewHosts.removeAll { $0.view == nil || $0.view === host }
            arViewHosts.append(WeakARViewHost(host))
            activateARViewHost(host)
        } else if let fallback = arViewHosts.reversed().compactMap(\.view).first(where: { $0.window != nil }) {
            activateARViewHost(fallback)
        }
    }

    func activateARViewHost(_ host: UIView) {
        arViewHosts.removeAll { $0.view == nil }
        // SwiftUI updates every mounted host when shared engine state changes. Only
        // window attachment may change their priority; an update underneath a sheet
        // must leave the foreground camera where it is.
        let preferred = arViewHosts.reversed().compactMap(\.view).first(where: { $0.window != nil })
            ?? arViewHosts.last?.view
        guard preferred === host else { return }

        guard arView.superview !== host else {
            arView.frame = host.bounds
            return
        }
        arView.removeFromSuperview()
        arView.frame = host.bounds
        arView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(arView)
    }

    func unregisterARViewHost(_ host: UIView) {
        arViewHosts.removeAll { $0.view == nil || $0.view === host }
        if existingARView?.superview === host { existingARView?.removeFromSuperview() }
        if let fallback = arViewHosts.reversed().compactMap(\.view).first(where: { $0.window != nil }) {
            activateARViewHost(fallback)
        }
    }

    func requestPin() {
        transition(to: .placing, message: String(localized: "Yüzey doğrulanıyor…"))
        let point = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        if let query = arView.makeRaycastQuery(from: point, allowing: .existingPlaneGeometry, alignment: .any),
           let exact = arView.session.raycast(query).first {
            place(result: exact, quality: .planeGeometry, source: .planeGeometry)
            return
        }

        guard trackingQuality == .normal else {
            transition(to: .approximateOffered, message: String(localized: "Tarama henüz hazır değil. Çevreyi taramaya devam edin veya yaklaşık yerleştirin."))
            return
        }

        if isCandidateStable, latestEstimatedResult != nil {
            transition(
                to: .approximateOffered,
                message: String(localized: "Yalnız tahmini yüzey bulundu. Fiziksel kilit için düzlemi taramaya devam edin veya yaklaşık yerleştirmeyi açıkça seçin.")
            )
            return
        }

        transition(
            to: .approximateOffered,
            message: String(localized: "Bu noktada kararlı yüzey bulunamadı. Merkez halkayı yüzey üzerinde gezdirin veya yaklaşık yerleştirmeyi seçin.")
        )
    }

    /// Also valid after a physical pin whose world map could not be saved (`.placed`/`.mapping`):
    /// the physical anchor is then replaced by a new approximate one without persistence.
    /// States from which an approximate (free-space) placement may be offered.
    private static let approximatePlacementStates: [PinSessionState] = [.scanning, .candidateReady, .approximateOffered, .placed, .mapping]

    /// Whether "Yaklaşık yerleştir" can act right now: the session has started scanning and the
    /// camera delivers frames. Screens disable the button until then, so a tap during
    /// `initializing`/`coaching` (common in the first seconds on a physical device) cannot be
    /// swallowed without feedback.
    var canOfferApproximatePlacement: Bool {
        Self.approximatePlacementStates.contains(state) && hasRecentCameraFrame
    }

    /// Returns false when the session is not ready; the status message then says why.
    @discardableResult
    func offerApproximatePlacement() -> Bool {
        guard Self.approximatePlacementStates.contains(state) else {
            let notReady = String(localized: "Kamera hazırlanıyor. Yaklaşık yerleştirme birkaç saniye içinde kullanılabilir.")
            switch state {
            case .initializing, .coaching, .placing: transition(to: state, message: notReady)
            default: recordDiagnostic("Approximate placement refused in state \(state.rawValue)")
            }
            return false
        }
        transition(to: .approximateOffered, message: String(localized: "Yaklaşık yerleştirme seçildi. İçerik kameranın 0,8 m önünde konumlanacak."))
        return true
    }

    func placeApproximate() {
        guard state == .approximateOffered else {
            recordDiagnostic(String(localized: "Yaklaşık yerleştirme açık kullanıcı onayı olmadan reddedildi."))
            return
        }
#if targetEnvironment(simulator)
        let cameraTransform = arView.session.currentFrame?.camera.transform ?? matrix_identity_float4x4
#else
        guard let frame = arView.session.currentFrame else {
            transition(to: .failed, message: String(localized: "Kamera pozu alınamadı. Tekrar deneyin."))
            return
        }
        let cameraTransform = frame.camera.transform
#endif
        place(
            transform: PinPoseMath.frontOfCamera(cameraTransform, distance: Self.approximateDistanceMeters),
            quality: .freeSpaceApproximate,
            source: .frontOfCamera,
            alignment: .freeSpace
        )
    }

    /// The ARKit anchor of the current pin (what ARCore hosts as a Cloud Anchor).
    func currentPinARAnchor() -> ARAnchor? {
        guard let id = currentAnchor?.id else { return nil }
        return arView.session.currentFrame?.anchors.first { $0.name == anchorName(for: id) }
    }

    /// Current pin transform (for geo-tagging).
    var currentPinTransform: simd_float4x4? {
        currentAnchor.flatMap { Self.unflatten($0.transform) }
    }

    /// Camera transform of the latest frame (what ARCore's hosting-quality estimate expects).
    var currentCameraTransform: simd_float4x4? {
        existingARView?.session.currentFrame?.camera.transform
    }

    /// Shows a post at a transform found by ARCore (resolved Cloud Anchor or Geospatial pose).
    /// `physical` distinguishes a surface-exact Cloud Anchor from a geospatial placement.
    func placeResolvedForViewing(transform: simd_float4x4, anchor sourceAnchor: SurfaceAnchor, physical: Bool) {
        if state != .scanning && state != .candidateReady && state != .approximateOffered {
            transition(to: .scanning, message: String(localized: "Konum bulundu, içerik hazırlanıyor…"))
        }
        transition(to: .placing, message: String(localized: "İçerik yerleştiriliyor…"))
        place(
            transform: transform,
            quality: physical ? sourceAnchor.pinQuality : .estimatedPlane,
            source: physical ? sourceAnchor.hitSource : .estimatedPlane,
            alignment: sourceAnchor.surfaceAlignment == .unknown ? .vertical : sourceAnchor.surfaceAlignment,
            id: sourceAnchor.id,
            captureGeoPose: false
        )
        currentAnchor?.geoPose = sourceAnchor.geoPose
        currentAnchor?.geospatial = sourceAnchor.geospatial
        currentAnchor?.persistence = sourceAnchor.persistence
        isRelocalizedContentVisible = true
        if state == .placed { transition(to: .relocalizing, message: String(localized: "İçerik açılıyor…")) }
        if state == .relocalizing || state == .placed {
            transition(to: .resolved, message: physical ? String(localized: "Yüzey bulundu. İçerik hazır.") : String(localized: "Konum bulundu. İçerik hazır."))
        }
    }

    /// Records the precise geospatial pose of the current pin.
    func attachGeospatial(_ pose: GeospatialPose) {
        currentAnchor?.geospatial = pose
    }

    func placeApproximateForViewing(anchor sourceAnchor: SurfaceAnchor) throws {
#if targetEnvironment(simulator)
        let cameraTransform = arView.session.currentFrame?.camera.transform ?? matrix_identity_float4x4
#else
        guard let frame = arView.session.currentFrame else { throw ARPinningError.mapUnavailable }
        let cameraTransform = frame.camera.transform
#endif
        if state != .scanning && state != .candidateReady && state != .approximateOffered {
            transition(to: .scanning, message: String(localized: "Yaklaşık görünüm hazırlanıyor…"))
        }
        transition(to: .placing, message: String(localized: "Yaklaşık görünüm yerleştiriliyor…"))
        place(
            transform: PinPoseMath.frontOfCamera(cameraTransform, distance: Self.approximateDistanceMeters),
            quality: .freeSpaceApproximate,
            source: .frontOfCamera,
            alignment: .freeSpace,
            id: sourceAnchor.id,
            captureGeoPose: false
        )
        currentAnchor?.geoPose = sourceAnchor.geoPose
        currentAnchor?.persistence = sourceAnchor.persistence
        isRelocalizedContentVisible = true
        if state == .placed {
            transition(to: .relocalizing, message: String(localized: "Yaklaşık görünüm açılıyor…"))
        }
        if state == .relocalizing || state == .placed {
            transition(to: .resolved, message: String(localized: "Yaklaşık görünüm kameranın 0,8 m önünde açıldı."))
        }
    }

    func placeVerticalWallForViewing(anchor sourceAnchor: SurfaceAnchor) throws {
#if targetEnvironment(simulator)
        let cameraTransform = arView.session.currentFrame?.camera.transform ?? matrix_identity_float4x4
#else
        guard let frame = arView.session.currentFrame else { throw ARPinningError.mapUnavailable }
        let cameraTransform = frame.camera.transform
#endif
        if state != .scanning && state != .candidateReady && state != .approximateOffered {
            transition(to: .scanning, message: String(localized: "Dikey duvar yüzeyi hazırlanıyor…"))
        }
        transition(to: .placing, message: String(localized: "Dikey duvara yerleştiriliyor…"))
        place(
            transform: PinPoseMath.frontOfCamera(cameraTransform, distance: Self.approximateDistanceMeters),
            quality: .planeGeometry,
            source: .planeGeometry,
            alignment: .vertical,
            resolvedNormal: SIMD3<Float>(0, 0, 1),
            id: sourceAnchor.id,
            captureGeoPose: false
        )
        currentAnchor?.geoPose = sourceAnchor.geoPose
        currentAnchor?.persistence = sourceAnchor.persistence
        currentAnchor?.physicalRectMeters = sourceAnchor.physicalRectMeters
        isRelocalizedContentVisible = true
        if state == .placed {
            transition(to: .relocalizing, message: String(localized: "Dikey duvar görünümü açılıyor…"))
        }
        if state == .relocalizing || state == .placed {
            transition(to: .resolved, message: String(localized: "Yüzey bulundu. İçerik hazır."))
        }
    }

    func saveWorldMap() async throws -> SavedWorldMapPackage {
        guard let anchor = currentAnchor else { throw ARPinningError.noAnchor }
        guard await waitForPersistableMapping() else {
            transition(to: .mapping, message: ARPinningError.mappingNotReady.localizedDescription)
            throw ARPinningError.mappingNotReady
        }
        transition(to: .mapping, message: String(localized: "Yüzey kaydı hazırlanıyor…"))

        let worldMap = try await captureCurrentWorldMap()
        let sendableMap = SendableWorldMap(map: worldMap)
        let mapData = try await Task.detached(priority: .utility) {
            try NSKeyedArchiver.archivedData(withRootObject: sendableMap.map, requiringSecureCoding: true)
        }.value
        // No camera frame is stored with a pin: relocalization uses the world map only, and a
        // frame could show people, homes or plates (privacy) while nothing ever read it back.
        var persistence = WorldLockPersistence(
            originalNativeAnchorId: anchor.id,
            hostedAt: Date()
        )
        // The user may re-pin while the map is captured: never attach this map to another anchor.
        guard currentAnchor?.id == anchor.id else { throw ARPinningError.mapUnavailable }
        let local = try await Task.detached(priority: .utility) {
            try Self.writeLocalPackage(mapData: mapData, referenceData: nil, anchorID: anchor.id)
        }.value
        guard currentAnchor?.id == anchor.id else { throw ARPinningError.mapUnavailable }
        persistence.assetURI = local.mapURL.absoluteString
        persistence.referenceImageURI = nil
        currentAnchor?.persistence = persistence
        transition(to: .publishReady, message: String(localized: "Yüzey kaydı hazır. Post yayınlanabilir."))
        return SavedWorldMapPackage(mapData: mapData, referenceImageData: nil, persistence: persistence)
    }

    private func waitForPersistableMapping() async -> Bool {
        let deadline = Date().addingTimeInterval(Self.mappingReadinessTimeoutSeconds)
        while Date() < deadline {
            if mappingQuality.canPersist,
               trackingQuality == .normal || trackingQuality == .limited {
                return true
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return mappingQuality.canPersist && (trackingQuality == .normal || trackingQuality == .limited)
    }

    private func captureCurrentWorldMap() async throws -> ARWorldMap {
        var lastError: Error = ARPinningError.mapUnavailable
        for attempt in 1...Self.worldMapCaptureMaximumAttempts {
            guard mappingQuality.canPersist,
                  trackingQuality == .normal || trackingQuality == .limited else {
                throw ARPinningError.mappingNotReady
            }
            do {
                let map = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ARWorldMap, Error>) in
                    arView.session.getCurrentWorldMap { map, error in
                        if let map { continuation.resume(returning: map) }
                        else { continuation.resume(throwing: error ?? ARPinningError.mapUnavailable) }
                    }
                }
                recordDiagnostic("World-map \(attempt). denemede alındı; \(map.anchors.count) anchor içeriyor.")
                return map
            } catch {
                lastError = error
                recordDiagnostic("World-map alma denemesi \(attempt)/\(Self.worldMapCaptureMaximumAttempts) başarısız: \(error.localizedDescription)")
                if attempt < Self.worldMapCaptureMaximumAttempts {
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
        }
        throw lastError
    }

    func restoreWorldMap(data: Data, expectedAnchor: SurfaceAnchor?) async throws {
        try Task.checkCancellation()
        let generation = sessionGeneration
        let owner = cameraOwnerGeneration
        let unarchived = try await Task.detached(priority: .userInitiated) {
            // Accepts both compressed (uploaded) and raw archives.
            let raw = try WorldMapCodec.decode(data)
            return try NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: raw).map(SendableWorldMap.init(map:))
        }.value
        try Task.checkCancellation()
        guard sessionGeneration == generation, cameraOwnerGeneration == owner else { throw CancellationError() }
        guard let worldMap = unarchived?.map else {
            throw ARPinningError.invalidWorldMap
        }
        let restoredAnchor: ARAnchor?
        if let expectedAnchor {
            guard let match = worldMap.anchors.first(where: { $0.name == anchorName(for: expectedAnchor.id) }) else {
                throw ARPinningError.anchorMissing
            }
            restoredAnchor = match
        } else {
            restoredAnchor = nil
        }
        clearPlacedAnchors()
        currentAnchor = expectedAnchor
        activeInitialWorldMap = worldMap
        stopTrackedRaycast()
        let configuration = makeConfiguration()
        configuration.initialWorldMap = worldMap
        isRelocalizedContentVisible = false
        relocalizationDeadline = Date().addingTimeInterval(TimeInterval(Self.relocalizationTimeoutSeconds))
        transition(to: .relocalizing, message: String(localized: "Dünya konumu hazırlanıyor. Post desene bağlı değil."))
        arView.session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        // The feed normally keeps running across this run; the watchdog covers the case where it does not.
        startFrameWatchdog()

        if let expectedAnchor, let restored = restoredAnchor {
            installEntity(for: restored, visible: false, quality: expectedAnchor.pinQuality, alignment: expectedAnchor.surfaceAlignment)
        }
        beginRelocalizationTimeout()
    }

    /// Reuses a still-valid ARKit world coordinate space when a post is opened
    /// immediately after it was pinned. A fresh app launch has no preserved
    /// anchor/entity, so persisted posts still go through ARWorldMap relocalization.
    func resumePreservedWorldLock(anchorID: UUID, onSessionStarted: ((UUID) -> Void)? = nil) async -> Bool {
        guard currentAnchor?.id == anchorID,
              let entity = anchorEntities[anchorID] else { return false }

        guard await ensureLiveCameraSession(onSessionStarted: onSessionStarted) else { return false }
        let generation = sessionGeneration
        let ownerGeneration = cameraOwnerGeneration
        for _ in 0..<50 where trackingQuality != .normal {
            guard !Task.isCancelled,
                  sessionGeneration == generation,
                  ownsCameraSession(ownerGeneration) else { return false }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
        }
        guard !Task.isCancelled,
              sessionGeneration == generation,
              ownsCameraSession(ownerGeneration),
              trackingQuality == .normal,
              arView.session.currentFrame?.anchors.contains(where: {
                  $0.name == anchorName(for: anchorID)
              }) == true else { return false }

        transition(to: .relocalizing, message: String(localized: "Korunan fiziksel yüzey doğrulanıyor…"))
        entity.isEnabled = true
        isRelocalizedContentVisible = true
        transition(to: .resolved, message: String(localized: "AR lock yeniden bulundu."))
        return true
    }

    /// Starts a clean physical-surface scan after ARWorldMap relocalization
    /// cannot recognize a low-feature environment.
    func prepareGuidedRelock() async -> Bool {
        await prepareNewPinSession()
    }

    /// Relocks the post to the live ARKit plane in front of the camera.
    /// World-map visual features are ignored so a changed floor/wall pattern
    /// still keeps the post in the room.
    func recoverWithoutVisualPattern(from sourceAnchor: SurfaceAnchor) async throws {
        guard await beginAimAssistedReveal() else { throw ARPinningError.cameraDenied }
        for _ in 0..<120 {
            if revealIfSurfaceReady(from: sourceAnchor) { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        throw ARPinningError.noAnchor
    }

    func beginAimAssistedReveal(onSessionStarted: ((UUID) -> Void)? = nil) async -> Bool {
        guard !Task.isCancelled else { return false }
        relocalizationTimeoutTask?.cancel()
        relocalizationTimeoutTask = nil
        relocalizationDeadline = nil
        activeInitialWorldMap = nil
        return await prepareNewPinSession(compassAligned: true, onSessionStarted: onSessionStarted)
    }

    /// Places the saved post on the plane currently in front of the camera.
    /// Returns false until tracking and a real plane are ready. No user confirm.
    @discardableResult
    func revealIfSurfaceReady(from sourceAnchor: SurfaceAnchor) -> Bool {
        if state == .resolved, currentAnchor?.id == sourceAnchor.id { return true }
        guard trackingQuality == .normal else { return false }
        guard arView.bounds.width > 1, arView.bounds.height > 1 else { return false }

        let preferred = raycastAlignment(for: sourceAnchor.surfaceAlignment)
        let point = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        guard let result = existingPlane(at: point, alignment: preferred) else {
            return false
        }

        switch state {
        case .scanning, .candidateReady:
            transition(to: .placing, message: String(localized: "Post dünya konumunda açılıyor…"))
        case .placing, .placed, .relocalizing:
            break
        default:
            return false
        }

        let pose = pinPose(for: result)
        place(
            transform: pose?.transform ?? result.worldTransform,
            quality: .planeGeometry,
            source: .planeGeometry,
            alignment: pose?.alignment ?? surfaceAlignment(result: result),
            resolvedNormal: pose?.normal ?? surfaceNormal(for: result),
            id: sourceAnchor.id,
            captureGeoPose: false
        )
        currentAnchor?.geoPose = sourceAnchor.geoPose
        currentAnchor?.persistence = sourceAnchor.persistence
        currentAnchor?.physicalRectMeters = sourceAnchor.physicalRectMeters
        if state == .placed {
            transition(to: .relocalizing, message: String(localized: "Post dünya konumunda duruyor."))
        }
        isRelocalizedContentVisible = true
        if state == .relocalizing || state == .placed {
            transition(to: .resolved, message: String(localized: "Yüzey bulundu. İçerik hazır."))
        }
        return state == .resolved
    }

    /// Reattaches the saved post only to a currently detected ARKit plane.
    /// This deliberately rejects estimated/free-space placement.
    func confirmGuidedRelock(from sourceAnchor: SurfaceAnchor) throws {
        guard revealIfSurfaceReady(from: sourceAnchor) else {
            throw ARPinningError.noAnchor
        }
    }

    func attachPersistence(_ persistence: WorldLockPersistence) {
        currentAnchor?.persistence = persistence
        transition(to: .publishReady, message: persistence.storagePath == nil ? String(localized: "Yüzey kaydı cihazda hazır.") : String(localized: "Yüzey kaydı güvenli depolamaya yüklendi."))
    }

    func diagnosticsJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(diagnostics)
    }

    func render(post: LociPost, displayedText: String? = nil) async throws {
        guard let anchorEntity = anchorEntities[post.anchorBundle.anchor.id],
              let model = anchorEntity.findEntity(named: "surface-content") as? ModelEntity else {
            throw ARPinningError.renderAnchorMissing
        }
        let generation = UUID()
        contentRenderGeneration = generation
        if case .video(let url)? = post.contentSource {
            let size = SpatialContentRenderer.physicalSize(for: post)
            model.model?.mesh = MeshResource.generatePlane(
                width: size.width,
                height: size.height,
                cornerRadius: min(size.width, size.height) * 0.04
            )
            let player = AVPlayer(url: url)
            model.model?.materials = [VideoMaterial(avPlayer: player)]
            videoPlayers[post.id] = player
            player.play()
            renderedPostID = post.id
            return
        }
        guard let rendered = await contentRenderer.renderPost(post, displayedText: displayedText) else { throw ARPinningError.renderContentUnavailable }
        guard !Task.isCancelled, contentRenderGeneration == generation,
              anchorEntities[post.anchorBundle.anchor.id] === anchorEntity else { throw CancellationError() }
        let image = rendered.image
        let size = SpatialContentRenderer.physicalSize(
            for: post,
            renderedPixelSize: CGSize(width: image.width, height: image.height)
        )
        model.model?.mesh = MeshResource.generatePlane(
            width: size.width,
            height: size.height,
            cornerRadius: min(size.width, size.height) * 0.04
        )
        var options = TextureResource.CreateOptions(semantic: .color)
        options.mipmapsMode = .allocateAndGenerateAll
        let texture = try TextureResource.generate(from: image, withName: nil, options: options)
        var material = UnlitMaterial()
        material.color = .init(tint: .white, texture: .init(texture))
        material.blending = .transparent(opacity: .init(floatLiteral: 1.0))
        model.model?.materials = [material]

        model.findEntity(named: Self.gifVideoEntityName)?.removeFromParent()
        videoPlayers.removeValue(forKey: post.id)?.pause()
        gifLoopers.removeValue(forKey: post.id)
        if let gif = post.gif, let area = rendered.gifRect {
            attachGifVideo(gif, area: area, bubbleSize: size, to: model, postID: post.id)
        }
        renderedPostID = post.id
    }

    private static let gifVideoEntityName = "gif-video"

    /// Plays the GIF MP4 (muted, looping) over the GIF area of the message bubble. The plane is
    /// added only once the video is ready, so the poster frame stays visible while it loads or if it fails.
    private func attachGifVideo(_ gif: GifReference, area: CGRect, bubbleSize: PhysicalRectMeters, to model: ModelEntity, postID: UUID) {
        let width = bubbleSize.width * Float(area.width)
        let height = bubbleSize.height * Float(area.height)
        let position = SIMD3<Float>(
            (Float(area.midX) - 0.5) * bubbleSize.width,
            (0.5 - Float(area.midY)) * bubbleSize.height,
            0.001
        )
        let generation = contentRenderGeneration
        Task { [weak self, weak model] in
            // KLIPY media URLs are read from KLIPY; a failure leaves the poster frame and never
            // touches the AR session.
            guard let videoURL = await KlipyMediaResolver.shared.media(for: gif)?.videoURL else { return }
            guard let self, let model, self.contentRenderGeneration == generation, self.videoPlayers[postID] == nil else { return }
            let player = AVQueuePlayer()
            player.isMuted = true
            player.preventsDisplaySleepDuringVideoPlayback = false
            let looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: videoURL))
            self.videoPlayers[postID] = player
            self.gifLoopers[postID] = looper
            for _ in 0..<100 {
                if player.currentItem?.status == .readyToPlay { break }
                if player.currentItem?.status == .failed { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard self.videoPlayers[postID] === player else { return }
            guard player.currentItem?.status == .readyToPlay else {
                self.videoPlayers[postID] = nil
                self.gifLoopers[postID] = nil
                return
            }
            let video = ModelEntity(
                mesh: .generatePlane(width: width, height: height, cornerRadius: min(width, height) * 0.03),
                materials: [VideoMaterial(avPlayer: player)]
            )
            video.name = Self.gifVideoEntityName
            video.position = position
            model.addChild(video)
            player.play()
        }
    }

    var isCandidateStable: Bool {
        guard candidateSamples.count >= 5,
              let first = candidateSamples.first,
              let last = candidateSamples.last,
              last.date.timeIntervalSince(first.date) >= Self.estimatedStabilityDuration else { return false }
        let maxDistance = candidateSamples.map { simd_distance($0.position, first.position) }.max() ?? .greatestFiniteMagnitude
        let maxAngle = candidateSamples.map { sample -> Float in
            let dot = min(1, max(-1, simd_dot(sample.normal, first.normal)))
            return acos(dot) * 180 / .pi
        }.max() ?? .greatestFiniteMagnitude
        return maxDistance <= Self.estimatedMaximumPositionDrift && maxAngle <= Self.estimatedMaximumNormalDriftDegrees
    }

    private var supportsSceneReconstruction: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let configuration = ARWorldTrackingConfiguration()
        configuration.planeDetection = [.horizontal, .vertical]
        configuration.worldAlignment = compassWorldAlignment ? .gravityAndHeading : .gravity
        configuration.environmentTexturing = .none
        configuration.isLightEstimationEnabled = false
        if supportsSceneReconstruction {
            configuration.sceneReconstruction = .mesh
        }
        return configuration
    }

    private func observeLifecycle() {
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let view = self.existingARView, self.state != .idle else { return }
                view.session.pause()
                self.hasRecentCameraFrame = false
                self.lastFrameReceivedAt = nil
                self.transition(to: .interrupted, message: String(localized: "Uygulama arka planda; AR oturumu duraklatıldı."))
            }
        })
        notificationTokens.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state == .interrupted, !self.pausedForThermalPressure else { return }
                self.resumeInterruptedSession()
            }
        })
        notificationTokens.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                FieldTestLog.record("thermal", ["state": FieldTestLog.thermalName(ProcessInfo.processInfo.thermalState)])
                guard let self else { return }
                if ProcessInfo.processInfo.thermalState == .critical {
                    // Nothing to pause (and nothing to resume later) when AR is not running.
                    guard let view = self.existingARView, self.state != .idle else { return }
                    self.pausedForThermalPressure = true
                    view.session.pause()
                    self.hasRecentCameraFrame = false
                    self.lastFrameReceivedAt = nil
                    self.transition(to: .interrupted, message: String(localized: "Cihaz sıcaklığı yüksek; AR geçici olarak duraklatıldı."))
                } else if self.pausedForThermalPressure {
                    self.pausedForThermalPressure = false
                    if UIApplication.shared.applicationState == .active, self.state == .interrupted {
                        self.resumeInterruptedSession()
                    }
                }
            }
        })
        notificationTokens.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            Task {
                guard let self else { return }
                await self.contentRenderer.handleMemoryPressure()
            }
        })
    }

    private func resumeInterruptedSession() {
        guard let activeInitialWorldMap else {
            startSession(reset: false)
            return
        }
        transition(to: .relocalizing, message: String(localized: "AR oturumu yeniden eşleştiriliyor."))
        let configuration = makeConfiguration()
        configuration.initialWorldMap = activeInitialWorldMap
        hasRecentCameraFrame = false
        lastFrameReceivedAt = nil
        arView.session.run(configuration)
        startFrameWatchdog()
        beginRelocalizationTimeout()
    }

    // MARK: Camera feed health

    private func resetDarkFeed() {
        darkFeedDetector.reset()
        lastLumaSampleAt = .distantPast
        if isCameraFeedDark { isCameraFeedDark = false }
    }

    private func stopFrameWatchdog() {
        frameWatchdogTask?.cancel()
        frameWatchdogTask = nil
        cameraFeedExpectedSince = nil
        cameraRecoveryAttempts = 0
        lastFrameWatchdogTickAt = nil
    }

    /// Runs while a session is supposed to deliver frames. Ends when the session is replaced
    /// (new generation), stopped or failed.
    private func startFrameWatchdog() {
        frameWatchdogTask?.cancel()
        cameraFeedExpectedSince = Date()
        cameraRecoveryAttempts = 0
        lastFrameWatchdogTickAt = nil
#if !targetEnvironment(simulator)
        let generation = sessionGeneration
        frameWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: ARCameraHealth.watchdogInterval) } catch { return }
                guard let self, self.sessionGeneration == generation else { return }
                guard self.checkCameraFeed(now: Date()) else { return }
            }
        }
#endif
    }

    /// Returns false when the watchdog should stop.
    private func checkCameraFeed(now: Date) -> Bool {
        switch state {
        case .idle, .failed, .permissionRequired:
            return false
        case .interrupted:
            // Paused on purpose (background, phone call, heat). Count from the moment it resumes.
            cameraFeedExpectedSince = now
            return true
        default:
            break
        }
        // The delegate callbacks stop while the app is not active; do not treat that as a stall.
        guard UIApplication.shared.applicationState == .active else {
            cameraFeedExpectedSince = now
            return true
        }
        // Frames arrive on the main thread. If this check itself ran late, the main thread was
        // busy or the app was suspended, so the missing frames say nothing about the camera.
        let previousTick = lastFrameWatchdogTickAt
        lastFrameWatchdogTickAt = now
        if let previousTick, now.timeIntervalSince(previousTick) > 1.5 {
            cameraFeedExpectedSince = now
            return true
        }
        switch ARCameraHealth.action(
            now: now,
            expectedSince: cameraFeedExpectedSince ?? now,
            lastFrameAt: lastFrameReceivedAt,
            attempts: cameraRecoveryAttempts
        ) {
        case .healthy:
            if cameraRecoveryAttempts != 0 { cameraRecoveryAttempts = 0 }
        case .waiting:
            hideStaleCameraFeed(now: now)
        case .rerun:
            hideStaleCameraFeed(now: now)
            cameraRecoveryAttempts += 1
            cameraFeedExpectedSince = now
            let message = "AR camera feed stalled; rerun \(cameraRecoveryAttempts)/\(ARCameraHealth.maximumRecoveryAttempts) state=\(state.rawValue)"
            logger.error("\(message, privacy: .public)")
            recordDiagnostic(message)
            rerunCameraFeed()
        case .fail:
            failCameraFeed()
            return false
        }
        return true
    }

    /// Shows the "preparing camera" card instead of a frozen or black camera view.
    private func hideStaleCameraFeed(now: Date) {
        guard hasRecentCameraFrame else { return }
        if let lastFrameReceivedAt, now.timeIntervalSince(lastFrameReceivedAt) < ARCameraHealth.stallThreshold { return }
        hasRecentCameraFrame = false
    }

    /// Runs the session again without changing its generation, so screens waiting on it keep waiting.
    private func rerunCameraFeed() {
        let configuration = makeConfiguration()
        if state == .relocalizing, let activeInitialWorldMap {
            configuration.initialWorldMap = activeInitialWorldMap
        }
        arView.session.run(configuration, options: [])
    }

    /// The camera produced no usable feed: release it and leave a state every AR screen can retry from.
    private func failCameraFeed(
        message: String = String(localized: "Kameradan canlı görüntü alınamadı. Tekrar deneyin.")
    ) {
        stopFrameWatchdog()
        existingARView?.session.pause()
        hasRecentCameraFrame = false
        lastFrameReceivedAt = nil
        resetDarkFeed()
        transition(to: .failed, message: message)
    }

    /// Whether a recoverable ARKit failure may be answered with one fresh session: only before
    /// anything is pinned, because a restart drops every anchor.
    private var canAutoRestartAfterFailure: Bool {
        guard !didAutoRestartAfterFailure, currentAnchor == nil, activeInitialWorldMap == nil else { return false }
        switch state {
        case .initializing, .coaching, .scanning, .candidateReady: return true
        default: return false
        }
    }

    private func handleSessionFailure(domain: String, code: Int) {
        let message = "AR session failed: \(domain) \(code) state=\(state.rawValue)"
        logger.error("\(message, privacy: .public)")
        recordDiagnostic(message)
        switch ARCameraHealth.failureKind(domain: domain, code: code) {
        case .cameraDenied:
            stopFrameWatchdog()
            hasRecentCameraFrame = false
            lastFrameReceivedAt = nil
            transition(to: .failed, error: .cameraDenied)
        case .restartable where canAutoRestartAfterFailure:
            didAutoRestartAfterFailure = true
            hasRecentCameraFrame = false
            lastFrameReceivedAt = nil
            stopTrackedRaycast()
            latestEstimatedResult = nil
            candidateSamples.removeAll()
            candidateQuality = nil
            arView.session.run(makeConfiguration(), options: [.resetTracking, .removeExistingAnchors])
            startFrameWatchdog()
            beginTrackedRaycastWhenReady()
        case .restartable, .fatal:
            failCameraFeed(message: String(localized: "AR oturumu beklenmedik şekilde durdu. Tekrar deneyin."))
        }
    }

    func beginTrackedRaycastWhenReady(attempt: Int = 0) {
        guard state != .idle, state != .failed else { return }
        guard trackedRaycast == nil else { return }
        guard arView.bounds.width > 1,
              arView.bounds.height > 1,
              arView.session.currentFrame != nil else {
            scheduleTrackedRaycastRetry(attempt: attempt)
            return
        }
        let center = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        guard let query = arView.makeRaycastQuery(from: center, allowing: .estimatedPlane, alignment: .any) else {
            scheduleTrackedRaycastRetry(attempt: attempt)
            return
        }
        let generation = sessionGeneration
        let throttler = TrackedRaycastThrottler()
        self.raycastThrottler = throttler
        trackedRaycast = arView.session.trackedRaycast(query) { [weak self, weak throttler] results in
            guard let result = results.first, let throttler, throttler.shouldDispatch() else { return }
            Task { @MainActor [weak self] in
                defer { throttler.didFinish() }
                guard let self, self.sessionGeneration == generation else { return }
                self.acceptCandidate(result)
            }
        }
    }

    private func scheduleTrackedRaycastRetry(attempt: Int) {
        guard attempt < 120 else {
            transition(to: .failed, message: String(localized: "AR raycast hazırlanamadı. Tekrar deneyin."))
            return
        }
        let generation = sessionGeneration
        Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            guard !Task.isCancelled, let self, self.sessionGeneration == generation else { return }
            self.beginTrackedRaycastWhenReady(attempt: attempt + 1)
        }
    }

    private func acceptCandidate(_ result: ARRaycastResult) {
        guard currentAnchor == nil else {
            stopTrackedRaycast()
            return
        }
        switch state {
        case .placed, .mapping, .publishReady, .resolved, .relocalizing, .idle, .failed, .interrupted:
            return
        default:
            break
        }
        latestEstimatedResult = result
        guard trackingQuality == .normal else {
            candidateSamples.removeAll()
            candidateQuality = nil
            transition(to: .scanning, message: String(localized: "Tarama netleşiyor; telefonu yavaş hareket ettirin."))
            return
        }
        let now = Date()
        let center = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        if let query = arView.makeRaycastQuery(from: center, allowing: .existingPlaneGeometry, alignment: .any),
           arView.session.raycast(query).first != nil {
            candidateQuality = .planeGeometry
            transition(to: .candidateReady, message: String(localized: "Yüzey hazır. Yüzeye sabitle’ye dokunun."))
            return
        }
        guard Self.shouldAppendCandidateSample(last: candidateSamples.last?.date, now: now) else { return }
        let transform = result.worldTransform
        let position = SIMD3(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
        let normal = surfaceNormal(for: result)
        candidateSamples.append(CandidateSample(date: now, position: position, normal: normal))
        if candidateSamples.count > 5 { candidateSamples.removeFirst(candidateSamples.count - 5) }
        candidateQuality = nil
        if isCandidateStable {
            candidateQuality = .estimatedPlane
            transition(to: .candidateReady, message: String(localized: "Yüzey hazır. Yüzeye sabitle’ye dokunun."))
        } else {
            transition(to: .scanning, message: String(localized: "Yüzey doğrulanıyor; sabit tutun."))
        }
    }

    private func probeCenterCandidateIfNeeded(now: Date = Date()) {
        guard state == .scanning, trackingQuality == .normal, currentAnchor == nil else { return }
        if let lastCandidateProbeDate,
           now.timeIntervalSince(lastCandidateProbeDate) < Self.candidateProbeMinimumInterval {
            return
        }
        lastCandidateProbeDate = now
        let center = CGPoint(x: arView.bounds.midX, y: arView.bounds.midY)
        guard arView.bounds.width > 1, arView.bounds.height > 1 else { return }

        if let exactQuery = arView.makeRaycastQuery(from: center, allowing: .existingPlaneGeometry, alignment: .any),
           let exact = arView.session.raycast(exactQuery).first {
            acceptCandidate(exact)
            return
        }
        if let estimatedQuery = arView.makeRaycastQuery(from: center, allowing: .estimatedPlane, alignment: .any),
           let estimated = arView.session.raycast(estimatedQuery).first {
            acceptCandidate(estimated)
        }
    }

    nonisolated static func shouldAppendCandidateSample(last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= candidateSampleMinimumInterval
    }

    private func place(result: ARRaycastResult, quality: PinQuality, source: PinHitSource) {
        if let pose = pinPose(for: result) {
            place(transform: pose.transform, quality: quality, source: source, alignment: pose.alignment, resolvedNormal: pose.normal)
            return
        }
        place(
            transform: result.worldTransform,
            quality: quality,
            source: source,
            alignment: surfaceAlignment(result: result),
            resolvedNormal: surfaceNormal(for: result)
        )
    }

    private func place(
        transform: simd_float4x4,
        quality: PinQuality,
        source: PinHitSource,
        alignment: SurfaceAlignment,
        resolvedNormal: SIMD3<Float>? = nil,
        id: UUID = UUID(),
        captureGeoPose: Bool = true
    ) {
        stopTrackedRaycast()
        clearPlacedAnchors()
        let anchor = ARAnchor(name: anchorName(for: id), transform: transform)
        arView.session.add(anchor: anchor)
        installEntity(for: anchor, visible: true, quality: quality, alignment: alignment)
        let normal = resolvedNormal ?? normalizedSurfaceNormal(transform)
        let surfaceAnchor = SurfaceAnchor(
            id: id,
            transform: Self.flatten(transform),
            pinQuality: quality,
            hitSource: source,
            surfaceAlignment: alignment,
            trackingQuality: trackingQuality,
            worldMappingStatus: mappingQuality,
            surfaceNormal: quality.isPhysicalSurface ? Vector3(x: normal.x, y: normal.y, z: normal.z) : nil,
            physicalRectMeters: .default
        )
        currentAnchor = surfaceAnchor
        if quality.isPhysicalSurface { physicalPinPlacedAt = Date() }
        if captureGeoPose {
            let owner = cameraOwnerGeneration
            Task { @MainActor [weak self] in
                guard let self, let pose = await geoPoseCapture.capture() else { return }
                self.applyCapturedGeoPose(pose, to: id, cameraOwner: owner)
            }
        }
        candidateQuality = quality
        let label = quality == .freeSpaceApproximate ? String(localized: "Yaklaşık yerleştirme · 0,8 m") : String(localized: "Fiziksel yüzeye sabitlendi")
        transition(to: .placed, message: label)
    }

    @discardableResult
    func applyCapturedGeoPose(_ pose: GeoPose, to anchorID: UUID, cameraOwner: UUID) -> Bool {
        guard ownsCameraSession(cameraOwner), currentAnchor?.id == anchorID else { return false }
        currentAnchor?.geoPose = pose
        recordDiagnostic("GPS ve heading placement'a eklendi.")
        return true
    }

    private func installEntity(for anchor: ARAnchor, visible: Bool, quality: PinQuality?, alignment: SurfaceAlignment) {
        let entity = AnchorEntity(anchor: anchor)
        let mesh = MeshResource.generatePlane(
            width: PhysicalRectMeters.preview.width,
            height: PhysicalRectMeters.preview.height,
            cornerRadius: PhysicalRectMeters.previewCornerRadius
        )
        let color: UIColor = quality == .freeSpaceApproximate ? .systemOrange : .systemMint
        let material = SimpleMaterial(color: color.withAlphaComponent(0.82), isMetallic: false)
        let model = ModelEntity(mesh: mesh, materials: [material])
        model.name = "surface-content"
        if alignment == .horizontal {
            model.orientation = simd_quatf(angle: -.pi / 2, axis: SIMD3<Float>(1, 0, 0))
            model.position.y = 0.003
        } else {
            model.position.z = 0.003
        }
        entity.addChild(model)
        entity.isEnabled = visible
        arView.scene.addAnchor(entity)
        if let id = UUID(uuidString: anchor.name?.replacingOccurrences(of: "lociar_surface_", with: "") ?? "") {
            anchorEntities[id] = entity
        }
    }

    private func clearPlacedAnchors() {
        contentRenderGeneration = UUID()
        renderedPostID = nil
        videoPlayers.values.forEach { $0.pause() }
        videoPlayers.removeAll()
        gifLoopers.removeAll()
        for entity in anchorEntities.values { entity.removeFromParent() }
        anchorEntities.removeAll()
        for anchor in existingARView?.session.currentFrame?.anchors ?? [] where anchor.name?.hasPrefix("lociar_surface_") == true {
            existingARView?.session.remove(anchor: anchor)
        }
        currentAnchor = nil
        isRelocalizedContentVisible = false
    }

    private func beginRelocalizationTimeout() {
        guard relocalizationTimeoutTask == nil else { return }
        if relocalizationDeadline == nil {
            relocalizationDeadline = Date().addingTimeInterval(TimeInterval(Self.relocalizationTimeoutSeconds))
        }
        relocalizationTimeoutTask = Task { @MainActor [weak self] in
            guard let self, let deadline = self.relocalizationDeadline else { return }
            let remaining = max(0, deadline.timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            self.relocalizationTimeoutTask = nil
            if self.activeInitialWorldMap != nil,
               ![.resolved, .failed, .idle].contains(self.state) {
                self.relocalizationDeadline = nil
                self.transition(to: .failed, message: String(localized: "Kaydedilen çevre bulunamadı. Post desene değil konuma bağlı; mevcut yüzeye bağlanılıyor."))
            } else if self.state == .resolved {
                self.relocalizationDeadline = nil
            }
        }
    }

    private func transition(to next: PinSessionState, message: String) {
        // Candidate tracking calls this for every raycast sample (~20 Hz) with the same state and
        // text. Observation notifies on every assignment, equal or not, so a repeat would redraw the
        // AR overlay and append a diagnostic each time; a repeat changes nothing, so skip it.
        if next == state, message == statusMessage, ![.idle, .failed, .interrupted].contains(next) { return }
        guard state.canTransition(to: next) else {
            let rejected = "Geçersiz AR durum geçişi: \(state.rawValue) → \(next.rawValue)"
            diagnostics.append(makeDiagnosticSnapshot(message: rejected))
            return
        }
        state = next
        if next == .failed || next == .idle || next == .interrupted { stopTrackedRaycast() }
        if next != .failed { failureReason = nil }
        statusMessage = message
        logger.info("AR state=\(next.rawValue, privacy: .public) tracking=\(self.trackingQuality.rawValue, privacy: .public) mapping=\(self.mappingQuality.rawValue, privacy: .public) message=\(message, privacy: .public)")
        diagnostics.append(makeDiagnosticSnapshot(message: message))
        if diagnostics.count > 500 { diagnostics.removeFirst(diagnostics.count - 500) }
        recordFieldTest("ar_state")
    }

    private func transition(to next: PinSessionState, error: ARPinningError) {
        if next == .failed { failureReason = error }
        transition(to: next, message: error.localizedDescription)
    }

    private func recordDiagnostic(_ message: String) {
        diagnostics.append(makeDiagnosticSnapshot(message: message))
        if diagnostics.count > 500 { diagnostics.removeFirst(diagnostics.count - 500) }
        recordFieldTest("ar_diag")
    }

    /// Mirrors the newest diagnostic snapshot into the field-test file (no-op unless switched on).
    private func recordFieldTest(_ event: String) {
        guard FieldTestLog.isEnabled, let last = diagnostics.last else { return }
        FieldTestLog.record(event, [
            "state": last.state.rawValue, "tracking": last.trackingQuality.rawValue, "mapping": last.mappingQuality.rawValue,
            "planes": String(last.planeAnchorCount), "features": String(last.rawFeaturePointCount),
            "sinceStart": last.secondsSinceSessionStart.map { String(format: "%.2f", $0) } ?? "",
            "sincePin": last.secondsSincePhysicalPin.map { String(format: "%.2f", $0) } ?? "",
            "message": last.message
        ])
    }

    private func makeDiagnosticSnapshot(message: String) -> PinDiagnosticSnapshot {
        let now = Date()
        return PinDiagnosticSnapshot(
            timestamp: now,
            state: state,
            trackingQuality: trackingQuality,
            mappingQuality: mappingQuality,
            pinQuality: currentAnchor?.pinQuality ?? candidateQuality,
            hitSource: currentAnchor?.hitSource,
            surfaceAlignment: currentAnchor?.surfaceAlignment,
            anchorID: currentAnchor?.id,
            message: message,
            rawFeaturePointCount: rawFeaturePointCount,
            planeAnchorCount: planeAnchorCount,
            meshAnchorCount: meshAnchorCount,
            secondsSinceSessionStart: sessionStartedAt.map { now.timeIntervalSince($0) },
            secondsSincePhysicalPin: physicalPinPlacedAt.map { now.timeIntervalSince($0) }
        )
    }

    private func raycastAlignment(for alignment: SurfaceAlignment) -> ARRaycastQuery.TargetAlignment {
        switch alignment {
        case .horizontal: return .horizontal
        case .vertical: return .vertical
        case .angled, .freeSpace, .unknown: return .any
        }
    }

    private func existingPlane(
        at point: CGPoint,
        alignment: ARRaycastQuery.TargetAlignment
    ) -> ARRaycastResult? {
        guard let query = arView.makeRaycastQuery(
            from: point,
            allowing: .existingPlaneGeometry,
            alignment: alignment
        ) else { return nil }
        return arView.session.raycast(query).first
    }

    private func surfaceAlignment(result: ARRaycastResult) -> SurfaceAlignment {
        switch result.targetAlignment {
        case .horizontal: return .horizontal
        case .vertical: return .vertical
        case .any:
            let normal = normalizedSurfaceNormal(result.worldTransform)
            if abs(normal.y) > 0.75 { return .horizontal }
            if abs(normal.y) < 0.35 { return .vertical }
            return .angled
        @unknown default: return .unknown
        }
    }

    private func normalizedSurfaceNormal(_ transform: simd_float4x4) -> SIMD3<Float> {
        simd_normalize(SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z))
    }

    private func surfaceNormal(for result: ARRaycastResult) -> SIMD3<Float> {
        let transform = result.worldTransform
        switch result.targetAlignment {
        case .horizontal:
            return simd_normalize(SIMD3(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z))
        case .vertical, .any:
            return normalizedSurfaceNormal(transform)
        @unknown default:
            return normalizedSurfaceNormal(transform)
        }
    }

    /// Upright pose for a surface hit (`PinPoseMath.surface`). The normal is the plane anchor's
    /// y-axis (an ARKit plane lies in its anchor's x-z plane), else the hit's y-axis.
    private func pinPose(for result: ARRaycastResult) -> PinPose? {
        guard let camera = arView.session.currentFrame?.camera.transform else { return nil }
        let hit = result.worldTransform
        let normalSource = (result.anchor as? ARPlaneAnchor)?.transform ?? hit
        return PinPoseMath.surface(
            position: PinPoseMath.vector(hit.columns.3),
            normal: PinPoseMath.vector(normalSource.columns.1),
            camera: camera
        )
    }

    private func anchorName(for id: UUID) -> String { "lociar_surface_\(id.uuidString)" }

    static func unflatten(_ values: [Float]) -> simd_float4x4? {
        guard values.count == 16 else { return nil }
        return simd_float4x4(
            SIMD4(values[0], values[1], values[2], values[3]),
            SIMD4(values[4], values[5], values[6], values[7]),
            SIMD4(values[8], values[9], values[10], values[11]),
            SIMD4(values[12], values[13], values[14], values[15])
        )
    }

    static func flatten(_ matrix: simd_float4x4) -> [Float] {
        [matrix.columns.0, matrix.columns.1, matrix.columns.2, matrix.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
    }

    nonisolated private static func writeLocalPackage(mapData: Data, referenceData: Data?, anchorID: UUID) throws -> (mapURL: URL, referenceURL: URL?) {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw ARPinningError.mapUnavailable
        }
        var directory = support.appendingPathComponent("LociARWorldMaps", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: directory.path
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let mapURL = directory.appendingPathComponent("\(anchorID.uuidString).lociarmap")
        try mapData.write(to: mapURL, options: .atomic)
        var referenceURL: URL?
        if let referenceData {
            let url = directory.appendingPathComponent("\(anchorID.uuidString).jpg")
            try referenceData.write(to: url, options: .atomic)
            referenceURL = url
        }
        return (mapURL, referenceURL)
    }
}

private struct SendableWorldMap: @unchecked Sendable { let map: ARWorldMap }
/// ARFrame is not Sendable; it is handed to the main actor once and not retained there.
private struct SendableARFrame: @unchecked Sendable { let frame: ARFrame }
private final class TrackedRaycastThrottler: @unchecked Sendable {
    private let lock = NSLock()
    private var isDispatching = false
    private var lastDispatchTime: TimeInterval = 0
    private let minimumInterval: TimeInterval = 0.05

    func shouldDispatch() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = CACurrentMediaTime()
        guard !isDispatching, (now - lastDispatchTime) >= minimumInterval else { return false }
        isDispatching = true
        lastDispatchTime = now
        return true
    }

    func didFinish() {
        lock.lock()
        defer { lock.unlock() }
        isDispatching = false
    }
}

private final class WeakARViewHost {
    weak var view: UIView?
    init(_ view: UIView) { self.view = view }
}

extension ARPinningEngine: ARSessionDelegate {
    nonisolated func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        let quality: TrackingQuality
        let message: String
        switch camera.trackingState {
        case .normal:
            quality = .normal
            message = String(localized: "Tracking hazır.")
        case .limited(let reason):
            quality = .limited
            switch reason {
            case .initializing: message = String(localized: "AR başlatılıyor.")
            case .excessiveMotion: message = String(localized: "Cihazı daha yavaş hareket ettirin.")
            case .insufficientFeatures: message = String(localized: "Daha dokulu veya aydınlık bir yüzeye yönelin.")
            case .relocalizing: message = String(localized: "Kaydedilmiş çevre aranıyor.")
            @unknown default: message = String(localized: "Tracking sınırlı.")
            }
        case .notAvailable:
            quality = .unavailable
            message = String(localized: "Tracking kullanılamıyor.")
        }
        Task { @MainActor [weak self] in
            guard let self, ![.idle, .permissionRequired, .failed].contains(self.state) else { return }
            self.trackingQuality = quality
            let contentLocked: Bool = {
                switch self.state {
                case .placed, .mapping, .publishReady, .resolved: return self.currentAnchor != nil
                default: return false
                }
            }()
            let trackingMessage: String
            if contentLocked, quality == .limited {
                trackingMessage = String(localized: "Çevre değişti; post dünya konumunda duruyor.")
            } else {
                trackingMessage = message
            }
            if quality != .normal, !contentLocked {
                self.candidateSamples.removeAll()
                self.candidateQuality = nil
            }
            if quality == .normal,
               self.trackedRaycast == nil,
               self.activeInitialWorldMap == nil,
               self.currentAnchor == nil {
                self.beginTrackedRaycastWhenReady()
            }
            if self.state == .relocalizing {
                if quality == .normal {
                    self.isRelocalizedContentVisible = true
                    self.anchorEntities.values.forEach { $0.isEnabled = true }
                    self.transition(to: .resolved, message: String(localized: "AR lock yeniden bulundu."))
                } else {
                    // During initial-world-map recovery ARKit normally reports
                    // `.limited(.relocalizing)`. Keep the dedicated state so the
                    // bounded recovery timer cannot be bypassed by the generic
                    // initializing/scanning transitions below.
                    self.transition(to: .relocalizing, message: trackingMessage)
                }
            } else if self.state == .resolved, quality == .unavailable {
                self.transition(to: .relocalizing, message: String(localized: "Tracking kesildi. Post dünya konumunda bekliyor."))
                self.beginRelocalizationTimeout()
            } else if contentLocked {
                self.isRelocalizedContentVisible = true
                self.anchorEntities.values.forEach { $0.isEnabled = true }
            } else if ![.idle, .permissionRequired, .placed, .publishReady, .mapping, .resolved, .failed].contains(self.state) {
                self.transition(to: quality == .normal ? .scanning : .initializing, message: trackingMessage)
            }
        }
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let quality: WorldMappingQuality
        switch frame.worldMappingStatus {
        case .notAvailable: quality = .notAvailable
        case .limited: quality = .limited
        case .extending: quality = .extending
        case .mapped: quality = .mapped
        @unknown default: quality = .notAvailable
        }
        let lookingX = Double(-frame.camera.transform.columns.2.x)
        let lookingY = Double(-frame.camera.transform.columns.2.y)
        let lookingZ = Double(-frame.camera.transform.columns.2.z)
        let pitch = asin(max(-1, min(1, lookingY))) * 180 / .pi
        var yaw = atan2(lookingX, -lookingZ) * 180 / .pi
        if yaw < 0 { yaw += 360 }
        let featurePointCount = frame.rawFeaturePoints?.points.count ?? 0
        let planeCount = frame.anchors.reduce(into: 0) { count, anchor in
            if anchor is ARPlaneAnchor { count += 1 }
        }
        let meshCount = frame.anchors.reduce(into: 0) { count, anchor in
            if anchor is ARMeshAnchor { count += 1 }
        }
        let sample = FrameSample(
            quality: quality, pitch: pitch, yaw: yaw,
            featurePointCount: featurePointCount, planeCount: planeCount, meshCount: meshCount
        )
        // No delegateQueue is set, so ARKit calls this on the main thread: handle the frame inline
        // instead of allocating a Task per frame (60 Hz). The fallback hop keeps it safe if a
        // delegate queue is ever configured.
        let forwarded = SendableARFrame(frame: frame)
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.handleFrame(forwarded.frame, sample: sample) }
        } else {
            Task { @MainActor [weak self] in self?.handleFrame(forwarded.frame, sample: sample) }
        }
    }

    private struct FrameSample: Sendable {
        let quality: WorldMappingQuality
        let pitch: Double
        let yaw: Double
        let featurePointCount: Int
        let planeCount: Int
        let meshCount: Int
    }

    /// Diagnostic counters change nearly every frame; publishing them at most this often keeps
    /// views that read them from re-rendering at frame rate.
    nonisolated static let frameCountersMinimumInterval: TimeInterval = 0.25

    private func handleFrame(_ frame: ARFrame, sample: FrameSample) {
        guard ![.idle, .permissionRequired, .failed, .interrupted].contains(state) else { return }
        // ARCore (Geospatial + Cloud Anchors) runs on these same ARKit frames, every frame.
        frameSink?(frame)
        let now = Date()
        let quality = sample.quality
        let mappingChanged = mappingQuality != quality
        lastFrameReceivedAt = now
        if !hasRecentCameraFrame { hasRecentCameraFrame = true }
        if now.timeIntervalSince(lastLumaSampleAt) >= 1 {
            lastLumaSampleAt = now
            if let luma = ARCameraHealth.averageLuma(frame.capturedImage) {
                let dark = darkFeedDetector.update(luma: luma, now: now)
                if dark != isCameraFeedDark { isCameraFeedDark = dark }
            }
        }
        if mappingChanged { mappingQuality = quality }
        if let anchor = currentAnchor, anchor.worldMappingStatus != quality {
            currentAnchor?.worldMappingStatus = quality
        }
        if mappingChanged || now.timeIntervalSince(lastFrameCountersAt) >= Self.frameCountersMinimumInterval {
            lastFrameCountersAt = now
            if rawFeaturePointCount != sample.featurePointCount { rawFeaturePointCount = sample.featurePointCount }
            if planeAnchorCount != sample.planeCount { planeAnchorCount = sample.planeCount }
            if meshAnchorCount != sample.meshCount { meshAnchorCount = sample.meshCount }
        }
        if abs(cameraPitchDegrees - sample.pitch) >= 1.5 {
            cameraPitchDegrees = sample.pitch
        }
        if compassWorldAlignment {
            let shouldPublish = cameraYawDegrees.map { abs($0 - sample.yaw) >= 1.5 } ?? true
            if shouldPublish { cameraYawDegrees = sample.yaw }
        } else if cameraYawDegrees != nil {
            cameraYawDegrees = nil
        }
        if mappingChanged || lastFrameDiagnosticAt.map({ now.timeIntervalSince($0) >= 5 }) != false {
            lastFrameDiagnosticAt = now
            let message = "AR frame: \(mappingDiagnosticLog)"
            logger.info("\(message, privacy: .public)")
            recordDiagnostic(message)
        }
        probeCenterCandidateIfNeeded()
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor [weak self] in
            guard let self, ![.idle, .permissionRequired, .failed].contains(self.state) else { return }
#if targetEnvironment(simulator)
            self.hasRecentCameraFrame = true
#else
            self.hasRecentCameraFrame = false
            self.lastFrameReceivedAt = nil
            self.transition(to: .interrupted, message: String(localized: "AR oturumu kesildi."))
#endif
        }
    }

    nonisolated func sessionInterruptionEnded(_ session: ARSession) {
        Task { @MainActor [weak self] in
            guard let self, self.state == .interrupted, !self.pausedForThermalPressure else { return }
#if targetEnvironment(simulator)
            self.hasRecentCameraFrame = true
            if self.state == .interrupted { self.transition(to: .scanning, message: String(localized: "Simülatör kamerası sınırlı. Pin arayüzü açık.")) }
#else
            self.resumeInterruptedSession()
#endif
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
#if !targetEnvironment(simulator)
        let failure = error as NSError
        let failureDomain = failure.domain
        let failureCode = failure.code
#endif
        Task { @MainActor [weak self] in
            guard let self, ![.idle, .permissionRequired].contains(self.state) else { return }
#if targetEnvironment(simulator)
            self.hasRecentCameraFrame = true
            self.trackingQuality = .normal
            if self.state == .failed || self.state == .interrupted {
                self.transition(to: .initializing, message: String(localized: "Simülatör kamerası sınırlı. Pin arayüzü açık."))
            }
            if self.state == .initializing {
                self.transition(to: .scanning, message: String(localized: "Simülatör kamerası sınırlı. Pin arayüzü açık."))
            }
#else
            self.handleSessionFailure(domain: failureDomain, code: failureCode)
#endif
        }
    }

    nonisolated func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }
}

// MARK: - Pin pose

/// A pin's pose and the surface it sits on.
struct PinPose: Sendable {
    let transform: simd_float4x4
    /// Unit surface normal, pointing toward the camera.
    let normal: SIMD3<Float>
    let alignment: SurfaceAlignment
}

/// Builds pin poses from the hit point, the surface normal, gravity and the camera. ARKit's own
/// in-plane axes for a plane are arbitrary and change as the plane grows, and the camera's axes are
/// fixed to landscape; copying either turned a card 90° or made it face away (App Store 1.0.0,
/// reported 6 Dec 2026). `installEntity` lays a horizontal card flat (card up = anchor −Z) and
/// stands any other card in the anchor's x-y plane facing +Z.
enum PinPoseMath {
    /// Horizontal (|n.y| > 0.75): anchor +Y is the normal, +Z points toward the camera, so the flat
    /// card's top is away from the author and reads upright. Vertical/angled: anchor +Z is the normal
    /// and +Y is gravity-up within the surface. Nil without a usable normal.
    static func surface(position: SIMD3<Float>, normal rawNormal: SIMD3<Float>, camera: simd_float4x4) -> PinPose? {
        guard simd_length(rawNormal) > 1e-4, rawNormal.x.isFinite, rawNormal.y.isFinite, rawNormal.z.isFinite else { return nil }
        var normal = simd_normalize(rawNormal)
        let cameraPosition = vector(camera.columns.3)
        if simd_dot(normal, cameraPosition - position) < 0 { normal = -normal }
        let alignment: SurfaceAlignment = abs(normal.y) > 0.75 ? .horizontal : (abs(normal.y) < 0.35 ? .vertical : .angled)
        if alignment == .horizontal {
            // Straight overhead the direction to the camera vanishes; the bottom of the phone (portrait) is toward the author.
            let toward = inPlane(cameraPosition - position, normal: normal)
                ?? inPlane(deviceBottom(camera), normal: normal)
                ?? perpendicular(to: normal)
            let x = simd_normalize(simd_cross(normal, toward))
            let z = simd_cross(x, normal)
            return PinPose(transform: matrix(x: x, y: normal, z: z, position: position), normal: normal, alignment: .horizontal)
        }
        let axes = upright(facing: normal, camera: camera)
        return PinPose(transform: matrix(x: axes.x, y: axes.y, z: normal, position: position), normal: normal, alignment: alignment)
    }

    /// Free-space pose `distance` m in front of the camera, facing it, upright whichever way the phone is held.
    static func frontOfCamera(_ camera: simd_float4x4, distance: Float) -> simd_float4x4 {
        let back = simd_normalize(vector(camera.columns.2))
        let position = vector(camera.columns.3) - back * distance
        let axes = upright(facing: back, camera: camera)
        return matrix(x: axes.x, y: axes.y, z: back, position: position)
    }

    static func vector(_ column: SIMD4<Float>) -> SIMD3<Float> { SIMD3(column.x, column.y, column.z) }

    /// Right-handed x/y for a card facing `z`: y is gravity-up, or the top of the phone when looking
    /// almost straight up or down.
    private static func upright(facing z: SIMD3<Float>, camera: simd_float4x4) -> (x: SIMD3<Float>, y: SIMD3<Float>) {
        let up = inPlane(SIMD3(0, 1, 0), normal: z, minimum: 0.17)
            ?? inPlane(-deviceBottom(camera), normal: z)
            ?? perpendicular(to: z)
        let x = simd_normalize(simd_cross(up, z))
        return (x, simd_cross(z, x))
    }

    /// ARKit camera space: +X runs along the long side toward the bottom of the phone held upright.
    private static func deviceBottom(_ camera: simd_float4x4) -> SIMD3<Float> { vector(camera.columns.0) }

    /// `v` projected onto the plane with `normal`, unit length; nil when `v` is (nearly) along the normal.
    private static func inPlane(_ v: SIMD3<Float>, normal: SIMD3<Float>, minimum: Float = 0.05) -> SIMD3<Float>? {
        let length = simd_length(v)
        guard length > 1e-4 else { return nil }
        let unit = v / length
        let projected = unit - simd_dot(unit, normal) * normal
        let projectedLength = simd_length(projected)
        return projectedLength > minimum ? projected / projectedLength : nil
    }

    private static func perpendicular(to n: SIMD3<Float>) -> SIMD3<Float> {
        simd_normalize(simd_cross(n, abs(n.x) < 0.9 ? SIMD3<Float>(1, 0, 0) : SIMD3<Float>(0, 0, 1)))
    }

    private static func matrix(x: SIMD3<Float>, y: SIMD3<Float>, z: SIMD3<Float>, position: SIMD3<Float>) -> simd_float4x4 {
        simd_float4x4(SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(position, 1))
    }
}
