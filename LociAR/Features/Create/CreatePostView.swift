import CoreLocation
import AVFoundation
import SwiftData
import SwiftUI
import UIKit

struct CreatePostView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var openURL
    @Environment(AppSession.self) private var session
    @Environment(AppContainer.self) private var container
    @Environment(ARPinningEngine.self) private var engine
    @State private var placementSessionGeneration: UUID?
    @State private var selectedAnchor: SurfaceAnchor?
    @State private var caption = ""
    @State private var publishAnonymously = true
    /// Frozen once this id is submitted; retries must never change public attribution.
    @State private var intentAnonymously: Bool?
    /// The post's selected GIF (at most one); posts are a message: text and/or a GIF.
    @State private var selectedGif: GifReference?
    @State private var showGifPicker = false
    @State private var isPublishing = false
    /// Saves the chosen pin in the background while the author writes (PinCommitSession).
    @State private var commitSession: PinCommitSession?
    /// This editor started `commitSession` (map flow or a fallback here), so it cancels it on close.
    @State private var ownsCommit = false
    /// "Yayınla" was tapped while the pin is still being saved.
    @State private var waitingForSurface = false
    /// ARCore has seen the surface well enough to host it (or the save will not need to).
    @State private var cloudSaveReady = false
    /// One post id per editor session: a double tap or a retry after an error re-sends the same
    /// id, which createPost treats as an idempotent replay instead of a second post.
    @State private var postID = UUID()
    @State private var message: String?
    @State private var dismissAfterAlert = false
    /// After the first successful publish the app asks for notification permission (once the alert closes).
    @State private var askForNotificationsAfterAlert = false
    @State private var offerLocationSettings = false
    @State private var offerFallbackToApproximate = false
    @State private var mappingWaitExpired = false
    /// GPS fix taken while the author writes, for a pin that has none, so the publish tap does not wait for one.
    @State private var editorGeoPose: (anchorID: UUID, pose: GeoPose)?
    @FocusState private var isCaptionFocused: Bool

    /// `commit` is the background save the AR screen started for `anchor`, if any.
    init(anchor: SurfaceAnchor? = nil, commit: PinCommitSession? = nil) {
        _selectedAnchor = State(initialValue: anchor)
        _commitSession = State(initialValue: commit)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let anchor = selectedAnchor {
                    editor(anchor: anchor)
                        .background {
                            // The map flow's camera view leaves with the placement step; keep it
                            // mounted (unseen) until the pin is saved, as the save reads its frames.
                            if ownsCommit, commitSession?.isSaving == true {
                                ARViewContainer(engine: engine)
                                    .opacity(0.001)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                } else {
                    placementStep
                }
            }
            .navigationTitle(selectedAnchor == nil ? String(localized: "Yüzey seç") : String(localized: "İçerik oluştur"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Kapat") { dismiss() } }
            }
        }
        .arcoreDisclosure()
        // Trending GIFs load while the surface is chosen and the message written; so do the cold
        // starts of the callables the publish tap waits on.
        .task {
            GifPrefetch.trending(container.gifs)
            if !session.isLocalPreview { PublishWarmup.warm(.createPost, .registerCloudAnchor, .beginWorldMapUpload) }
        }
        .task(id: selectedAnchor?.id) { await prefetchGeoPose() }
        .alert("LociDrop", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            if offerLocationSettings {
                Button("Konum ayarlarını aç") {
                    offerLocationSettings = false
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
            }
            if offerFallbackToApproximate {
                Button("Yaklaşık olarak devam et") {
                    offerFallbackToApproximate = false
                    engine.offerApproximatePlacement()
                    engine.placeApproximate()
                    if let anchor = engine.currentAnchor { useAnchor(anchor) }
                }
                Button("Tekrar dene", role: .cancel) {
                    offerFallbackToApproximate = false
                    mappingWaitExpired = false
                    // Back to choosing a surface; the message and GIF stay.
                    choosePlacementAgain()
                }
            } else {
                Button("Tamam", role: .cancel) {
                    if askForNotificationsAfterAlert {
                        askForNotificationsAfterAlert = false
                        Task { await NotificationService.shared.requestAuthorizationInContext() }
                    }
                    if dismissAfterAlert { dismiss() }
                }
            }
        } message: { Text((message ?? "").localizedUI) }
        .task(id: engine.currentAnchor?.id) {
            mappingWaitExpired = false
            guard engine.currentAnchor?.pinQuality.isPhysicalSurface == true,
                  !physicalPlacementReady else { return }
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            if engine.currentAnchor?.pinQuality.isPhysicalSurface == true,
               !physicalPlacementReady {
                mappingWaitExpired = true
            }
        }
        .task(id: engine.currentAnchor?.id) {
            cloudSaveReady = false
            // Only the placement step waits; an editor opened with a pin never asks again.
            guard selectedAnchor == nil, let anchor = engine.currentAnchor, anchor.pinQuality.isPhysicalSurface,
                  anchor.persistence == nil else {
                cloudSaveReady = true
                return
            }
            if await PinCommitCoordinator.waitForHostingQuality(
                engine: engine, arcore: container.arcore,
                isOnline: container.connectivity.isOnline, isLocalPreview: session.isLocalPreview
            ) {
                cloudSaveReady = true
            }
        }
        .onChange(of: commitSession?.phase) { _, phase in surfaceSaveChanged(phase) }
        .onDisappear {
            if ownsCommit { commitSession?.cancel() }
            engine.stopSession(ifGenerationMatches: placementSessionGeneration)
        }
    }

    private var placementStep: some View {
        ZStack {
            ARViewContainer(engine: engine).ignoresSafeArea()
            if !engine.hasRecentCameraFrame {
                ARCameraBackdrop(failed: engine.state == .failed, message: engine.statusMessage)
            }
            if engine.hasRecentCameraFrame, engine.isCameraFeedDark {
                ARDarkCameraNotice()
            }
            Circle().stroke(engine.candidateQuality != nil ? LociTheme.accent : LociTheme.mediaOverlayText, lineWidth: LociTheme.Stroke.emphasis).frame(width: 54, height: 54)
            VStack {
                LociCard(appearance: isSearchingSurface ? .arSearch : .floating) {
                    VStack(alignment: .leading, spacing: LociTheme.Spacing.xs) {
                        HStack {
                            Image(systemName: placementSymbol)
                            Text(placementTitle.localizedUI)
                                .font(.caption.bold())
                            Spacer(minLength: 4)
                            ARCoreNoticeButton(usesARSearchSurface: isSearchingSurface)
                        }
                        .foregroundStyle(isSearchingSurface ? LociTheme.arSearchInk : (engine.candidateQuality == nil ? LociTheme.textPrimary : LociTheme.accent))
                        Text(placementGuidance.localizedUI)
                            .font(.footnote)
                            .foregroundStyle(isSearchingSurface ? LociTheme.arSearchInk.opacity(0.82) : LociTheme.secondaryText)
#if DEBUG
                        MappingDiagnosticDisclosure(
                            summary: engine.mappingDiagnosticSummary,
                            ink: isSearchingSurface ? LociTheme.arSearchInk.opacity(0.82) : LociTheme.secondaryText
                        )
#endif
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer()
                VStack(spacing: LociTheme.Spacing.m) {
                    if engine.state == .failed {
                        if placementUnsupported {
                            Label("AR bu cihazda desteklenmiyor", systemImage: "iphone.slash")
                                .font(.subheadline.weight(.semibold)).foregroundStyle(LociTheme.secondaryText)
                                .frame(maxWidth: .infinity, minHeight: LociTheme.Control.formButtonHeight)
                        } else if cameraPermissionDenied {
                            Button("Kamera ayarlarını aç", systemImage: "gear") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    openURL(url)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: LociTheme.Control.formButtonHeight)
                            .buttonStyle(LociPrimaryButtonStyle())
                        } else {
                            Button("Tekrar dene", systemImage: "arrow.clockwise") {
                                // The retry starts a new camera owner; keep its generation so closing the editor stops it.
                                Task { _ = await engine.prepareNewPinSession { placementSessionGeneration = $0 } }
                            }
                                .frame(maxWidth: .infinity, minHeight: LociTheme.Control.formButtonHeight)
                                .buttonStyle(LociPrimaryButtonStyle())
                        }
                    } else if let anchor = engine.currentAnchor {
                        Text(anchor.pinQuality == .freeSpaceApproximate ? String(localized: "Yaklaşık yerleştirme") : String(localized: "Yüzey bulundu"))
                            .font(.caption.bold()).foregroundStyle(anchor.pinQuality.isPhysicalSurface ? LociTheme.accent : LociTheme.warning)
                        if anchor.pinQuality.isPhysicalSurface && !physicalPlacementReady {
                            VStack(spacing: LociTheme.Spacing.xs) {
                                Label(mappingStatusTitle.localizedUI, systemImage: "viewfinder")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(LociTheme.secondaryText)
                                Text(mappingStatusGuidance.localizedUI)
                                    .font(.caption2)
                                    .foregroundStyle(LociTheme.secondaryText)
                                    .multilineTextAlignment(.center)
                            }
                            HStack(spacing: LociTheme.Spacing.m) {
                                Button("Tekrar tara", systemImage: "arrow.clockwise") {
                                    mappingWaitExpired = false
                                    engine.restartTracking()
                                }
                                .buttonStyle(LociSecondaryButtonStyle())
                                Button("Yaklaşık devam et") {
                                    engine.offerApproximatePlacement()
                                    engine.placeApproximate()
                                    if let approx = engine.currentAnchor { useAnchor(approx) }
                                }
                                .buttonStyle(LociSecondaryButtonStyle())
                                .disabled(!engine.canOfferApproximatePlacement)
                            }
                        }
                        Button("Bu yerleşimi kullan") { useAnchor(anchor) }
                            .buttonStyle(LociPrimaryButtonStyle())
                            .disabled(!canUsePlacement(anchor))
                            .accessibilityIdentifier("create-use-placement")
                    } else {
                        Button("Yüzeye sabitle") { engine.requestPin() }
                            .frame(maxWidth: .infinity, minHeight: LociTheme.Control.formButtonHeight)
                            .buttonStyle(LociPrimaryButtonStyle())
                            .accessibilityIdentifier("create-pin-surface")
                        Button {
                            engine.offerApproximatePlacement()
                            engine.placeApproximate()
                            if let anchor = engine.currentAnchor { useAnchor(anchor) }
                        } label: {
                            Label("Yaklaşık yerleştir", systemImage: "cube.transparent")
                        }
                        .buttonStyle(LociSecondaryButtonStyle())
                        .padding(.top, LociTheme.Spacing.xs)
                        // Disabled until the session scans with a live camera frame; an earlier tap
                        // would be refused by the engine and the screen would stay on "Yüzey seç".
                        .disabled(!engine.canOfferApproximatePlacement)
                        .accessibilityIdentifier("create-place-approximate")
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, LociTheme.Spacing.l)
                .padding(.vertical, LociTheme.Spacing.m)
            }
            .padding(LociTheme.Spacing.l)
        }
        .task {
            _ = await engine.prepareNewPinSession { generation in
                placementSessionGeneration = generation
            }
        }
        .onDisappear { if selectedAnchor == nil { engine.stopSession(ifGenerationMatches: placementSessionGeneration) } }
    }

    private var placementTitle: String {
        if engine.state == .failed { return placementUnsupported ? "AR desteklenmiyor" : String(localized: "Kamera açılamadı") }
        if engine.currentAnchor != nil { return String(localized: "Yerleştirme hazır") }
        if engine.candidateQuality == .planeGeometry { return String(localized: "Kesin yüzey hazır") }
        if engine.candidateQuality == .estimatedPlane { return String(localized: "Tahmini yüzey bulundu") }
        if engine.candidateQuality != nil { return String(localized: "Yüzey hazır") }
        if engine.state == .approximateOffered { return String(localized: "Yüzey bulunamadı") }
        return String(localized: "Yüzey aranıyor")
    }

    private var trackingUsableForPlacement: Bool {
        engine.trackingQuality == .normal || engine.trackingQuality == .limited
    }

    private var physicalPlacementReady: Bool {
        trackingUsableForPlacement && engine.mappingQuality.canPersist && cloudSaveReady
    }

    private var placementGuidance: String {
        if engine.state == .failed { return engine.statusMessage }
        if let anchor = engine.currentAnchor {
            if anchor.pinQuality.isPhysicalSurface, !physicalPlacementReady { return mappingStatusGuidance }
            return String(localized: "Yerleşim hazır.")
        }
        if engine.candidateQuality != nil { return String(localized: "Telefonu sabit tut ve Yüzeye sabitle’ye dokun.") }
        return String(localized: "Halkayı duvar veya masaya yönelt.")
    }

    private var mappingStatusTitle: String {
        // The ARKit map is usable but ARCore has not seen enough of the surface for its anchor yet.
        if engine.mappingQuality.canPersist, !cloudSaveReady { return String(localized: "Çevre haritası genişletiliyor") }
        switch engine.mappingQuality {
        case .notAvailable: return String(localized: "Çevre haritası başlatılıyor")
        case .limited: return String(localized: "Çevre haritası sınırlı")
        case .extending: return String(localized: "Çevre haritası genişletiliyor")
        case .mapped: return String(localized: "Çevre haritası hazır")
        }
    }

    private var mappingStatusGuidance: String {
        if engine.isPausedForThermalPressure {
            return String(localized: "Cihazı serin ve gölgeli bir yerde beklet. Sıcaklık normale dönünce AR taraması otomatik devam eder.")
        }
        if mappingWaitExpired {
            return String(localized: "Harita hazır olmadı. Daha iyi ışıkta dokulu yüzeyi farklı açılardan tara; sonra Tekrar tara'yı seç veya Kapat ile iptal et.")
        }
        if engine.mappingQuality.canPersist, !cloudSaveReady {
            return String(localized: "Devam etmek için telefonu dokulu yüzeyin çevresinde yavaşça gezdir ve ışığı artır.")
        }
        switch engine.mappingQuality {
        case .notAvailable:
            return String(localized: "Devam etmek için telefonu dokulu yüzeyin çevresinde yavaşça gezdir ve ışığı artır.")
        case .limited:
            return String(localized: "Yüzey kaydı sınırlı da olsa kullanılabilir. Daha sağlam kilit için telefonu yavaş gezdir.")
        case .extending:
            return String(localized: "Çevre haritası genişliyor. Yerleşimi şimdi kullanabilirsin.")
        case .mapped:
            return String(localized: "Yüzey kaydı hazır.")
        }
    }

    private func canUsePlacement(_ anchor: SurfaceAnchor) -> Bool {
        guard trackingUsableForPlacement else { return false }
        return !anchor.pinQuality.isPhysicalSurface || (engine.mappingQuality.canPersist && cloudSaveReady)
    }

    private var placementSymbol: String {
        if engine.state == .failed { return "exclamationmark.triangle.fill" }
        if engine.currentAnchor != nil { return "checkmark.seal.fill" }
        if engine.candidateQuality != nil { return "viewfinder.circle.fill" }
        return "viewfinder"
    }

    private var placementUnsupported: Bool {
        engine.state == .failed && engine.failureReason == .unsupported
    }

    private var cameraPermissionDenied: Bool {
        if UITestFixtures.cameraPermissionDenied { return true }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        return status == .denied || status == .restricted
    }

    private func editor(anchor: SurfaceAnchor) -> some View {
        // Posts are a message: text and/or one KLIPY GIF (no photos, videos, drawings or links).
        ScrollView {
            VStack(spacing: LociTheme.Spacing.l) {
                LociCard {
                    HStack(spacing: LociTheme.Spacing.m) {
                        if surfaceSaving {
                            ProgressView()
                                .tint(LociTheme.accent)
                                .frame(width: 28)
                        } else {
                            Image(systemName: anchor.pinQuality.isPhysicalSurface ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                .font(.title2)
                                .foregroundStyle(anchor.pinQuality.isPhysicalSurface ? LociTheme.accent : LociTheme.warning)
                        }
                        VStack(alignment: .leading) {
                            Text(anchor.pinQuality.isPhysicalSurface ? surfaceTitle(anchor.surfaceAlignment) : String(localized: "Yaklaşık yerleştirme"))
                                .font(.headline)
                            if surfaceSaving {
                                Text((commitSession?.statusText ?? String(localized: "Yüzey kaydediliyor…")).localizedUI)
                                    .font(.caption).foregroundStyle(LociTheme.secondaryText)
                                    .accessibilityIdentifier("create-saving-status")
                            } else {
                                Text(anchor.pinQuality.isPhysicalSurface ? String(localized: "İçerik bu fiziksel yüzeye sabitlenecek.") : String(localized: "İçerik kameranın 0,8 m önünde görünecek."))
                                    .font(.caption).foregroundStyle(LociTheme.secondaryText)
                            }
                        }
                        Spacer()
                        Button("Değiştir") { choosePlacementAgain() }
                            .buttonStyle(LociCompactButtonStyle())
                            .disabled(isPublishing)
                    }
                }

                LociCard {
                    VStack(alignment: .leading, spacing: LociTheme.Spacing.m) {
                        LociSectionLabel(title: String(localized: "Mesajın"), symbol: "text.quote")
                        TextField("Bir mesaj yaz…", text: $caption, axis: .vertical)
                            .lineLimit(2...6)
                            .padding(LociTheme.Spacing.m)
                            .background(LociTheme.field, in: RoundedRectangle(cornerRadius: LociTheme.Radius.small, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: LociTheme.Radius.small, style: .continuous).stroke(LociTheme.glassBorder))
                            .focused($isCaptionFocused)
                            .accessibilityIdentifier("create-caption")
                        HStack {
                            Spacer(minLength: 8)
                            Text(verbatim: "\(captionLength.formatted())/\(PostContentPolicy.maxCaptionUTF16Length)").font(.caption.monospacedDigit())
                                .foregroundStyle(captionLength <= PostContentPolicy.maxCaptionUTF16Length ? LociTheme.secondaryText : LociTheme.danger)
                        }
                        if captionLength > PostContentPolicy.maxCaptionUTF16Length {
                            Label("En fazla 140 karakter yazabilirsin.", systemImage: "exclamationmark.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(LociTheme.danger)
                        }
                    }
                }

                gifCard
                PublishingIdentityPicker(anonymously: $publishAnonymously)
                    .disabled(isPublishing || intentAnonymously != nil)
            }
            .padding(LociTheme.Spacing.l)
        }
        .sheet(isPresented: $showGifPicker) {
            GifPickerView { selectedGif = $0 }
        }
        .background(LociTheme.background)
        .scrollDismissesKeyboard(.immediately)
        .safeAreaInset(edge: .bottom) { publishBar(anchor: anchor) }
    }

    private var gifCard: some View {
        LociCard {
            VStack(alignment: .leading, spacing: LociTheme.Spacing.m) {
                LociSectionLabel(title: String(localized: "GIF"), symbol: "photo.stack")
                if let gif = selectedGif {
                    AnimatedGIFView(gif: gif)
                        .aspectRatio(min(max(gif.aspectRatio, 0.6), 1.8), contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: LociTheme.Radius.small, style: .continuous))
                        .overlay(alignment: .bottomLeading) { KlipyWatermark() }
                        .accessibilityIdentifier("create-gif-preview")
                    HStack {
                        Button("Değiştir") { showGifPicker = true }
                            .buttonStyle(LociCompactButtonStyle())
                        Button("Kaldır", role: .destructive) { selectedGif = nil }
                            .buttonStyle(LociCompactButtonStyle())
                            .accessibilityIdentifier("create-gif-remove")
                        Spacer()
                        KlipyPoweredByMark(height: 16)
                    }
                } else {
                    Button { showGifPicker = true } label: {
                        Label("GIF ekle", systemImage: "plus.circle.fill")
                            .frame(maxWidth: .infinity, minHeight: LociTheme.Control.minimumTapTarget)
                    }
                    .buttonStyle(LociSecondaryButtonStyle())
                    .accessibilityIdentifier("create-gif-add")
                }
            }
        }
    }

    private func publishBar(anchor: SurfaceAnchor) -> some View {
        VStack(spacing: LociTheme.Spacing.m) {
            // Keep dismissal in the keyboard-aware inset; the keyboard toolbar can receive
            // an invalid frame while this editor’s bottom inset is being resized.
            if isCaptionFocused {
                HStack {
                    Spacer()
                    Button("Bitti") {
                        isCaptionFocused = false
                        dismissKeyboard()
                    }
                    .fontWeight(.semibold)
                    .frame(minWidth: LociTheme.Control.minimumTapTarget, minHeight: LociTheme.Control.minimumTapTarget)
                    .accessibilityIdentifier("keyboard-done-button")
                }
            }
            Button {
                isCaptionFocused = false
                dismissKeyboard()
                startPublish(anchor: anchor)
            } label: {
                Label("Yüzeyde yayınla", systemImage: "paperplane.fill")
            }
            .buttonStyle(LociPrimaryButtonStyle(isBusy: isPublishing, busyTitle: waitingForSurface ? String(localized: "Yüzey kaydı bitiyor…") : String(localized: "Yayınlanıyor…")))
            .disabled(!canPublish)
            .accessibilityIdentifier("create-publish")
            if !hasMeaningfulContent {
                Text("Yayınlamak için bir mesaj yaz veya GIF ekle.")
                    .font(.caption2).foregroundStyle(LociTheme.secondaryText)
            }
        }
        .padding(.horizontal, LociTheme.Spacing.l)
        .padding(.top, LociTheme.Spacing.l)
        .padding(.bottom, LociTheme.Spacing.m)
        .background(LociTheme.background.opacity(0.98))
    }

    private var canPublish: Bool {
        !isPublishing && hasMeaningfulContent && captionLength <= PostContentPolicy.maxCaptionUTF16Length
    }

    /// The server limits captions to UTF-16 code units, so emoji
    /// count double here exactly as they do in createPost.
    private var captionLength: Int {
        caption.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count
    }

    private var isSearchingSurface: Bool {
        engine.candidateQuality == nil && engine.state != .failed
    }

    private func surfaceTitle(_ alignment: SurfaceAlignment) -> String {
        switch alignment {
        case .horizontal: String(localized: "Yatay yüzey hazır")
        case .vertical: String(localized: "Dikey yüzey hazır")
        case .angled: String(localized: "Açılı yüzey hazır")
        default: String(localized: "Yüzey hazır")
        }
    }

    private func publish(anchor: SurfaceAnchor, anonymously: Bool) async {
        guard case .signedIn(let user) = session.phase else {
            message = String(localized: "Yayınlamak için tekrar giriş yapın.")
            return
        }
        defer { isPublishing = false }

        var anchor = anchor
        if let geospatial = anchor.geospatial {
            // ARCore Geospatial beats GPS (meters vs. 5–20 m): use it for the map pin and distance checks.
            var pose = anchor.geoPose ?? GeoPose(latitude: geospatial.latitude, longitude: geospatial.longitude, heading: 0)
            pose.latitude = geospatial.latitude
            pose.longitude = geospatial.longitude
            pose.altitude = geospatial.altitude
            pose.accuracy = geospatial.horizontalAccuracy
            anchor.geoPose = pose
        }
        if anchor.geoPose == nil, engine.currentAnchor?.id == anchor.id, let captured = engine.currentAnchor?.geoPose {
            // The engine's capture at pin time finished after this editor copied the pin.
            anchor.geoPose = captured
        }
        if anchor.geoPose == nil, let prefetched = editorGeoPose, prefetched.anchorID == anchor.id {
            anchor.geoPose = prefetched.pose
        }
        if anchor.geoPose == nil {
            if let captured = await GeoPoseCaptureService().capture() {
                anchor.geoPose = captured
            }
        }
        if let accuracy = anchor.geoPose?.accuracy, accuracy > GeoPoseCaptureService.maximumPublishAccuracyMeters {
            // createPost rejects fixes worse than 100 m; ask for a better one instead of queueing a
            // post that would be dead-lettered on the server.
            if let retry = await GeoPoseCaptureService().capture(),
               (retry.accuracy ?? .infinity) <= GeoPoseCaptureService.maximumPublishAccuracyMeters {
                anchor.geoPose = retry
            } else {
                dismissAfterAlert = false
                message = String(localized: "Konum doğruluğu yayın için yeterli değil (\(Int(accuracy)) m). Açık bir alanda birkaç saniye bekleyip tekrar dene.")
                return
            }
        }
        if var geoPose = anchor.geoPose {
            geoPose.heading = GeoPoseCaptureService.validHeading(geoPose.heading) ?? 0
            anchor.geoPose = geoPose
        }
        if anchor.geoPose == nil {
            let status = CLLocationManager().authorizationStatus
            if status == .denied || status == .restricted {
                offerLocationSettings = true
            }
            dismissAfterAlert = false
            message = offerLocationSettings
                ? String(localized: "Post yayınlamak için konum iznini Ayarlar'dan açın.")
                : String(localized: "Konum alınamadı. Açık bir alanda kısa süre bekleyip tekrar deneyin.")
            return
        }

        var layers: [EditLayer] = []
        guard case let .signedIn(currentUser) = session.phase, currentUser.id == user.id else { return }
        let finalCaption = resolvedCaption
        let messageText = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !messageText.isEmpty {
            layers.append(EditLayer(id: UUID(), kind: .text, text: messageText, assetURL: nil, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0))
        }
        if let selectedGif {
            layers.append(EditLayer(id: UUID(), kind: .gif, text: nil, assetURL: nil, points: [], colorHex: "#FFFFFF", opacity: 1, scale: 1, rotation: 0, gif: selectedGif))
        }
        let post = LociPost(
            id: postID, creatorID: user.id, creatorHandle: user.handle, createdAt: Date(), caption: finalCaption,
            status: .pendingReview, visibility: .public, ageRating: .all,
            anchorBundle: AnchorBundle(anchor: anchor), editData: EditData(layers: layers), contentSource: nil,
            counts: PostCounts(), anonymous: anonymously
        )
        intentAnonymously = anonymously
        let router = container.router
        var closedEarly = false
        do {
            let outcome = try await container.publisher.submit(
                post,
                attemptRemote: !session.isLocalPreview && container.isBackendConfigured && container.connectivity.isOnline,
                modelContext: modelContext,
                onPersisted: {
                    // Draft and queue record are saved: close now and let createPost finish in the
                    // background (this Task is not tied to the view). The result reaches MainTabView.
                    closedEarly = true
                    router.backgroundPublishStarted()
                    dismiss()
                }
            )
            if closedEarly {
                router.backgroundPublishFinished(Self.backgroundNotice(for: outcome))
                return
            }
            dismissAfterAlert = true
            switch outcome {
            case .published(let receipt):
                askForNotificationsAfterAlert = true
                switch receipt.status {
                case .active:
                    message = String(localized: "Post yayınlandı. Keşfet ve profilinde görünür.")
                case .pendingReview:
                    message = String(localized: "Post gönderildi ve incelemeye alındı. Durumu Profil > Postlarım'dan takip edebilirsin.")
                default:
                    message = String(localized: "Post sunucuya kaydedildi. Durumu Profil > Postlarım'da görünür.")
                }
            case .queued(.offline):
                message = session.isLocalPreview
                    ? String(localized: "Post cihaz test modunda saklandı. Canlı backend bağlandığında yayınlanabilir.")
                    : String(localized: "İnternet bağlantısı yok. Post cihazda sıraya alındı ve bağlantı geri geldiğinde yeniden denenecek.")
            case .queued(.servicePaused):
                message = String(localized: "LociDrop geçici olarak durduruldu. Post cihazda sıraya alındı ve hizmet açıldığında yayınlanacak.")
            case .queued(.backendUnavailable):
                message = String(localized: "Yayın ilk denemede tamamlanamadı. Post Profil > Postlarım’da görünür; uygulama 15 saniyede bir yeniden dener veya ‘Şimdi yayınla’ ile hemen gönderebilirsin.")
            case .rejected(let reason):
                dismissAfterAlert = false
                message = reason
            }
        } catch {
            if closedEarly {
                router.backgroundPublishFinished(PublishNotice(message: String(localized: "Post yayınlanamadı. Profil > Postlarım’dan tekrar deneyebilirsin."), isSuccess: false))
                return
            }
            dismissAfterAlert = false
            message = String(localized: "Post cihazda güvenle saklanamadı. Alanı boşaltıp tekrar deneyin.")
        }
    }

    /// What the main screen shows for a publish whose editor already closed. nil: nothing to say.
    nonisolated static func backgroundNotice(for outcome: PublishOutcome) -> PublishNotice? {
        switch outcome {
        case .published(let receipt):
            receipt.status == .active
                ? PublishNotice(message: String(localized: "Post yayınlandı."), isSuccess: true)
                : PublishNotice(message: String(localized: "Post sunucuya kaydedildi. Durumu Profil > Postlarım'da görünür."), isSuccess: false)
        case .queued(.offline):
            PublishNotice(message: String(localized: "İnternet bağlantısı yok. Post cihazda sıraya alındı ve bağlantı geri geldiğinde yeniden denenecek."), isSuccess: false)
        case .queued(.servicePaused):
            PublishNotice(message: String(localized: "LociDrop geçici olarak durduruldu. Post cihazda sıraya alındı ve hizmet açıldığında yayınlanacak."), isSuccess: false)
        case .queued(.backendUnavailable):
            PublishNotice(message: String(localized: "Yayın ilk denemede tamamlanamadı. Post Profil > Postlarım’da görünür; uygulama 15 saniyede bir yeniden dener veya ‘Şimdi yayınla’ ile hemen gönderebilirsin."), isSuccess: false)
        case .rejected(let reason):
            PublishNotice(message: String(localized: "Post yayınlanamadı: \(reason)"), isSuccess: false)
        }
    }

    /// Takes a GPS fix while the author writes when the pin has none yet and the engine is not
    /// already capturing one for it (a pin the engine no longer tracks, e.g. after a camera restart).
    private func prefetchGeoPose() async {
        guard let anchor = selectedAnchor, anchor.geoPose == nil, anchor.geospatial == nil,
              editorGeoPose?.anchorID != anchor.id else { return }
        // Give the engine's own capture (started when the pin was placed) a moment first.
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        guard selectedAnchor?.id == anchor.id else { return }
        if engine.currentAnchor?.id == anchor.id, engine.currentAnchor?.geoPose != nil { return }
        guard let pose = await GeoPoseCaptureService().capture(), !Task.isCancelled, selectedAnchor?.id == anchor.id else { return }
        editorGeoPose = (anchor.id, pose)
    }

    private var hasMeaningfulContent: Bool {
        selectedGif != nil || !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private var resolvedCaption: String {
        let clean = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { return clean }
        // GIF-only posts still need a caption for the map, search and VoiceOver.
        return selectedGif != nil ? String(localized: "GIF") : String(localized: "Mekânsal post")
    }

    private var surfaceSaving: Bool { commitSession?.isSaving == true }

    /// Opens the editor at once; the pin is saved in the background while the author writes.
    private func useAnchor(_ anchor: SurfaceAnchor) {
        if ownsCommit { commitSession?.cancel() }
        commitSession = PinCommitSession.start(
            anchor, engine: engine, arcore: container.arcore,
            isOnline: container.connectivity.isOnline, isLocalPreview: session.isLocalPreview
        )
        ownsCommit = true
        selectedAnchor = anchor
    }

    /// Back to choosing a surface. A save this editor started stops; the AR screen's own save is
    /// left to it (choosing again restarts the camera, which ends that save as well).
    private func choosePlacementAgain() {
        if ownsCommit { commitSession?.cancel() }
        commitSession = nil
        ownsCommit = false
        selectedAnchor = nil
    }

    private func surfaceSaveChanged(_ phase: PinCommitSession.Phase?) {
        switch phase {
        case .committed?:
            if let saved = commitSession?.committedAnchor, saved.id == selectedAnchor?.id { selectedAnchor = saved }
            // The map flow ran its own camera only to save this pin.
            engine.stopSession(ifGenerationMatches: placementSessionGeneration)
        case .failed?:
            dismissAfterAlert = false
            offerFallbackToApproximate = true
            message = String(localized: "Fiziksel çevre haritası kaydedilemedi. Dilersen 'Yaklaşık olarak devam et' ile postunu hemen oluşturabilir veya tekrar tarayabilirsin.")
        case .saving?, .cancelled?, nil:
            break
        }
    }

    private func startPublish(anchor: SurfaceAnchor) {
        guard canPublish else { return }
        // Same text filter and link ban as createPost, checked on the device before the editor can close.
        if let refusal = PostTextPolicy.refusal(for: caption) {
            dismissAfterAlert = false
            message = refusal
            return
        }
        isPublishing = true
        let anonymous = intentAnonymously ?? publishAnonymously
        Task {
            guard let saved = await anchorAfterSurfaceSave(fallback: anchor) else {
                isPublishing = false
                return
            }
            await publish(anchor: saved, anonymously: anonymous)
        }
    }

    /// The pin to publish once its background save has finished. nil when the save failed (the
    /// alert from `surfaceSaveChanged` offers the way on) or was cancelled.
    private func anchorAfterSurfaceSave(fallback: SurfaceAnchor) async -> SurfaceAnchor? {
        guard let commitSession else { return fallback }
        waitingForSurface = commitSession.isSaving
        defer { waitingForSurface = false }
        switch await commitSession.result() {
        case .committed:
            return commitSession.committedAnchor ?? fallback
        case .cancelled:
            dismissAfterAlert = false
            message = String(localized: "Çevre haritası henüz kaydedilemedi. Aynı yüzeyi biraz daha tarayıp tekrar deneyin.")
            return nil
        case .saving, .failed:
            return nil
        }
    }
}
