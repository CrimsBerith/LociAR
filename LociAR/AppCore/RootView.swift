import SwiftUI
import SwiftData
@preconcurrency import FirebaseFirestore

struct RootView: View {
    @Environment(AppSession.self) private var session
    @Environment(AppContainer.self) private var container
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @AppStorage(LociAppearancePreference.storageKey) private var appearancePreference = LociAppearancePreference.system.rawValue
    @State private var syncLoop: Task<Void, Never>?
    @State private var updateRequired = AppVersionGate.isOutdated(current: AppVersionGate.currentVersion, minimum: AppVersionGate.cachedMinimum)
    @State private var lastVersionCheck: Date?

    private var preferredColorScheme: ColorScheme? {
        LociAppearancePreference(rawValue: appearancePreference)?.colorScheme
    }

    private var shouldShowOnboarding: Bool {
        #if DEBUG
        if UITestFixtures.signedOutSessionEnabled || UITestFixtures.authenticatedSessionEnabled {
            return false
        }
        #endif
        return !hasCompletedOnboarding
    }

    var body: some View {
        Group {
            if updateRequired {
                UpdateRequiredView()
            } else if shouldShowOnboarding {
                OnboardingView {
                    hasCompletedOnboarding = true
                }
            } else {
                switch session.phase {
                case .loading:
                    ZStack {
                        LociScreenBackground()
                        VStack(spacing: LociTheme.Spacing.xl) {
                            LociWordmark()
                            ProgressView().tint(LociTheme.accent)
                        }
                    }
                case .signedOut:
                    AuthView()
                case .signedIn(let user):
                    if user.isAnonymousAccount { AuthView() }
                    else { MainTabView(user: user).id(user.id) }
                case .passwordRecovery:
                    PasswordRecoveryView()
                }
            }
        }
        .preferredColorScheme(preferredColorScheme)
        .tint(LociTheme.accent)
        .task {
            await checkMinimumVersion()
            do {
                try LegacyMigrationCoordinator.run(modelContext: modelContext)
                try SyncQueueProcessor.migrateLegacyOwners(in: modelContext)
            } catch {
                DiagnosticsReporter.report(error, component: .backend)
            }
            await LocalAccountDeletion.resume(in: modelContext)
            // A failed read keeps every file: never sweep without knowing what drafts still need.
            if let referenced = try? LocalWorldMapReferences.fileNames(in: modelContext) {
                await MediaAssetStore.sweepUnreferencedWorldMaps(referenced: referenced)
            }
        }
        .onChange(of: session.phase) { previous, phase in
            if case let .signedIn(oldUser) = previous,
               case let .signedIn(newUser) = phase, oldUser.id != newUser.id {
                container.router.resetForAuthenticationGate()
            }
            if case .signedIn = phase {
                startSyncLoop()
            } else if case .signedOut = phase {
                stopSyncLoop()
                container.router.resetForAuthenticationGate()
            }
        }
        .onChange(of: container.connectivity.isOnline) { _, online in
            if online {
                if !session.isLocalPreview { Task { await NotificationService.shared.refreshForCurrentUser() } }
                startSyncLoop()
            } else {
                stopSyncLoop()
            }
        }
        .onChange(of: scenePhase) { previous, phase in
            if phase == .active {
                if !session.isLocalPreview { Task { await NotificationService.shared.refreshForCurrentUser() } }
                // Only a real return from the background re-validates the session. `.inactive`
                // blips (permission alerts, the Sign in with Apple sheet during account deletion,
                // Control Center) must not re-run ensureProfile or reset password recovery.
                if previous == .background, !session.isLocalPreview { Task { await session.bootstrap() } }
                if previous == .background { Task { await checkMinimumVersion() } }
                startSyncLoop()
            } else { stopSyncLoop() }
        }
    }

    /// At launch and on returns from the background, at most every 15 minutes. Fails open.
    private func checkMinimumVersion() async {
        guard container.isBackendConfigured, !session.isLocalPreview else { return }
        #if DEBUG
        if UITestFixtures.signedOutSessionEnabled || UITestFixtures.authenticatedSessionEnabled { return }
        #endif
        if let lastVersionCheck, Date().timeIntervalSince(lastVersionCheck) < 15 * 60 { return }
        guard case let .fetched(minimum) = await AppVersionGate.fetchMinimum() else { return }
        lastVersionCheck = Date()
        AppVersionGate.cachedMinimum = minimum
        updateRequired = AppVersionGate.isOutdated(current: AppVersionGate.currentVersion, minimum: minimum)
    }

    private func runSyncIfPossible() async {
        guard !session.isLocalPreview, container.isBackendConfigured, container.connectivity.isOnline,
              case .signedIn = session.phase else { return }
        guard case let .signedIn(user) = session.phase else { return }
        await SyncQueueProcessor.process(
            modelContext: modelContext,
            repository: container.posts,
            authenticatedUserID: user.id
        )
    }

    private func startSyncLoop() {
        guard scenePhase == .active, container.connectivity.isOnline,
              case .signedIn = session.phase else { return }
        syncLoop?.cancel()
        syncLoop = Task {
            while !Task.isCancelled {
                await runSyncIfPossible()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func stopSyncLoop() {
        syncLoop?.cancel()
        syncLoop = nil
    }
}

/// Server-set minimum app version: `app_config/ios.min_version`, set on the admin System page. Builds older
/// than it show only the update screen, so old builds can be retired before a server change that they would
/// not understand. A failed or missing read never blocks; the last value read is kept for offline launches.
enum AppVersionGate {
    static let appStoreURL = URL(string: "https://apps.apple.com/app/id6827311848")!
    private static let cacheKey = "app_min_version"

    enum Fetch: Equatable { case fetched(String?), failed }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    static var cachedMinimum: String? {
        get { UserDefaults.standard.string(forKey: cacheKey) }
        set { UserDefaults.standard.set(newValue, forKey: cacheKey) }
    }

    /// Dot-separated numeric comparison ("1.0.10" > "1.0.9", "1.1" == "1.1.0"). An unreadable version never blocks.
    static func isOutdated(current: String, minimum: String?) -> Bool {
        guard let minimum, let required = parts(minimum), let installed = parts(current) else { return false }
        for index in 0..<max(required.count, installed.count) {
            let have = index < installed.count ? installed[index] : 0
            let need = index < required.count ? required[index] : 0
            if have != need { return have < need }
        }
        return false
    }

    private static func parts(_ version: String) -> [Int]? {
        let pieces = version.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(pieces.count) else { return nil }
        let numbers = pieces.compactMap { Int($0) }.filter { $0 >= 0 }
        return numbers.count == pieces.count ? numbers : nil
    }

    static func fetchMinimum() async -> Fetch {
        do {
            let snapshot = try await Firestore.firestore().collection("app_config").document("ios").getDocument(source: .server)
            return .fetched(snapshot.get("min_version") as? String)
        } catch {
            return .failed
        }
    }
}

struct UpdateRequiredView: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
            LociScreenBackground()
            VStack(spacing: LociTheme.Spacing.xl) {
                Spacer()
                LociWordmark()
                Image(systemName: "arrow.down.app")
                    .font(.system(size: 44))
                    .foregroundStyle(LociTheme.accent)
                    .accessibilityHidden(true)
                Text("Güncelleme gerekli")
                    .font(.title2.bold())
                Text("LociDrop'un bu sürümü artık desteklenmiyor. Devam etmek için App Store'dan güncelle.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(LociTheme.secondaryText)
                Spacer()
                Button("App Store'da güncelle") { openURL(AppVersionGate.appStoreURL) }
                    .buttonStyle(LociPrimaryButtonStyle())
                    .accessibilityIdentifier("update-required-open-store")
            }
            .padding(LociTheme.Spacing.xl)
        }
    }
}
