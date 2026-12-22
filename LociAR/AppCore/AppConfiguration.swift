import Foundation
@preconcurrency import FirebaseAppCheck
@preconcurrency import FirebaseAuth
@preconcurrency import FirebaseCore
@preconcurrency import FirebaseFirestore
@preconcurrency import FirebaseFunctions
@preconcurrency import FirebaseStorage

struct AppConfiguration: Sendable {
    enum ConfigurationError: LocalizedError {
        case missingBackendConfiguration

        var errorDescription: String? {
            String(localized: "Bağlantı ayarları henüz tamamlanmadı. Uygulama yöneticisiyle iletişime geçin.")
        }
    }

    /// Values from the Firebase console (Project settings → Your apps → iOS). They are client
    /// identifiers, not secrets; access is enforced by Security Rules and App Check.
    struct FirebaseSettings: Sendable, Equatable {
        let apiKey: String
        let googleAppID: String
        let gcmSenderID: String
        let projectID: String
        let storageBucket: String
        let functionsRegion: String
    }

    let firebase: FirebaseSettings?
    let appleAuthEnabled: Bool
    /// The iOS OAuth client for Sign in with Google (`LOCIAR_GOOGLE_CLIENT_ID` in Config/Local.xcconfig).
    /// Nil hides the Google button.
    let googleClient: GoogleOAuthClient?
    /// Set only for local development (Config/Local.xcconfig, DEBUG builds): LAN IP of the Mac
    /// running `firebase emulators:start`. When present, Auth/Firestore/Storage/Functions are
    /// pointed at the local emulator suite instead of production, so app + Cloud Functions can be
    /// exercised end-to-end against a disposable demo project.
    let emulatorHost: String?
    let privacyPolicyURL: URL?
    let termsURL: URL?
    let supportURL: URL?

    static func load(bundle: Bundle = .main) -> AppConfiguration {
        func value(_ key: String) -> String? {
            guard let raw = bundle.object(forInfoDictionaryKey: key) as? String else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return isPlaceholder(trimmed) ? nil : trimmed
        }
        let appleAuthEnabled = bundle.object(forInfoDictionaryKey: "LOCIAR_APPLE_AUTH_ENABLED") as? Bool ?? false
        let emulatorHost = value("LOCIAR_EMULATOR_HOST")
        var firebase: FirebaseSettings?
        if let apiKey = value("LOCIAR_FIREBASE_API_KEY"),
           let appID = value("LOCIAR_FIREBASE_GOOGLE_APP_ID"),
           let senderID = value("LOCIAR_FIREBASE_GCM_SENDER_ID"),
           let projectID = value("LOCIAR_FIREBASE_PROJECT_ID"),
           let bucket = value("LOCIAR_FIREBASE_STORAGE_BUCKET"),
           isSafeFirebaseClientKey(apiKey) {
            firebase = FirebaseSettings(
                apiKey: apiKey,
                googleAppID: appID,
                gcmSenderID: senderID,
                projectID: projectID,
                storageBucket: bucket,
                functionsRegion: value("LOCIAR_FIREBASE_FUNCTIONS_REGION") ?? "us-central1"
            )
        }
        return AppConfiguration(
            firebase: firebase,
            appleAuthEnabled: appleAuthEnabled,
            googleClient: GoogleOAuthClient(clientID: value("LOCIAR_GOOGLE_CLIENT_ID") ?? UITestFixtures.googleButtonClientID),
            emulatorHost: emulatorHost,
            privacyPolicyURL: publicHTTPSURL(bundle.object(forInfoDictionaryKey: "LOCIAR_PRIVACY_URL") as? String),
            termsURL: publicHTTPSURL(bundle.object(forInfoDictionaryKey: "LOCIAR_TERMS_URL") as? String),
            supportURL: publicHTTPSURL(bundle.object(forInfoDictionaryKey: "LOCIAR_SUPPORT_URL") as? String)
        )
    }

    nonisolated static func isPlaceholder(_ value: String) -> Bool {
        value.isEmpty
            || value.contains("$(")
            || value.localizedCaseInsensitiveContains("YOUR-")
            || value.localizedCaseInsensitiveContains("placeholder")
    }

    static func publicHTTPSURL(_ rawValue: String?) -> URL? {
        guard let rawValue else { return nil }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isPlaceholder(trimmed),
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else { return nil }
        let placeholderHosts: Set<String> = ["example.com", "example.org", "example.net", "localhost"]
        if placeholderHosts.contains(host)
            || host.hasSuffix(".example.com")
            || host.hasSuffix(".example.org")
            || host.hasSuffix(".example.net") {
            return nil
        }
        return url
    }

    /// Firebase iOS API keys start with "AIza". Anything that looks like a server credential
    /// (service-account JSON, private key) must never ship in the app bundle.
    static func isSafeFirebaseClientKey(_ rawValue: String?) -> Bool {
        guard let rawValue else { return false }
        let key = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = key.lowercased()
        guard key.hasPrefix("AIza"), key.count >= 30, key.count <= 60,
              !lowercased.contains("private_key"),
              !lowercased.contains("service_account"),
              !lowercased.contains("begin ") else { return false }
        return key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    var isBackendConfigured: Bool { firebase != nil }

    /// Configures the default FirebaseApp once. Returns false when settings are missing, in which
    /// case the app stays fail-closed at the auth gate (same behaviour as before the migration).
    @MainActor
    @discardableResult
    func configureFirebaseIfNeeded() -> Bool {
        if FirebaseApp.isDefaultAppConfigured() { return true }
        guard let firebase else { return false }
#if DEBUG
        // Fixed, console-registered debug token: a reinstall must not mint a fresh random token that
        // nobody registered, or every production callable rejects the Debug build (ENFORCE_APP_CHECK).
        // AppCheckCore persists the token under `GACAppCheckDebugToken`; `FIRAAppCheckDebugToken` is
        // only honoured as an environment variable, never as a UserDefaults key.
        if ProcessInfo.processInfo.environment["FIRAAppCheckDebugToken"] == nil,
           ProcessInfo.processInfo.environment["AppCheckDebugToken"] == nil,
           let pinned = Self.pinnedAppCheckDebugToken(),
           UserDefaults.standard.string(forKey: Self.appCheckDebugTokenDefaultsKey) != pinned {
            UserDefaults.standard.set(pinned, forKey: Self.appCheckDebugTokenDefaultsKey)
        }
        AppCheck.setAppCheckProviderFactory(AppCheckDebugProviderFactory())
#else
        AppCheck.setAppCheckProviderFactory(LociAppCheckProviderFactory())
#endif
        let options = FirebaseOptions(googleAppID: firebase.googleAppID, gcmSenderID: firebase.gcmSenderID)
        options.apiKey = firebase.apiKey
        options.projectID = firebase.projectID
        options.storageBucket = firebase.storageBucket
        options.bundleID = Bundle.main.bundleIdentifier ?? "com.khankartal.lociar"
        FirebaseApp.configure(options: options)
        // Verification and password-reset emails follow the app language; without this Firebase sends
        // every user the console's template language (Turkish).
        Auth.auth().languageCode = Self.firebaseEmailLanguage(Bundle.main.preferredLocalizations.first)
#if DEBUG
        connectEmulatorsIfConfigured(functionsRegion: firebase.functionsRegion)
#endif
        return true
    }

    /// Firebase Auth email templates take BCP-47 language tags; the string catalog calls Chinese "zh-Hans".
    nonisolated static func firebaseEmailLanguage(_ localization: String?) -> String? {
        guard let localization = localization?.trimmingCharacters(in: .whitespaces),
              !localization.isEmpty, localization != "Base" else { return nil }
        switch localization {
        case "zh-Hans": return "zh-CN"
        case "zh-Hant": return "zh-TW"
        default: return localization
        }
    }

#if DEBUG
    /// UserDefaults key AppCheckCore reads its persisted debug token from (GACAppCheckDebugProvider.m).
    nonisolated static let appCheckDebugTokenDefaultsKey = "GACAppCheckDebugToken"
    /// The machine's debug token, registered under Firebase Console → App Check → iOS app → Manage
    /// debug tokens. It lives in the git-ignored Config/Local.xcconfig (LOCIAR_APPCHECK_DEBUG_TOKEN)
    /// and reaches Info.plist in Debug builds only; it is never written in source. Nil when unset:
    /// AppCheckCore then mints its own token and prints it in the Xcode console for registration.
    nonisolated static func pinnedAppCheckDebugToken(bundle: Bundle = .main) -> String? {
        appCheckDebugToken(from: bundle.object(forInfoDictionaryKey: "LOCIAR_APPCHECK_DEBUG_TOKEN") as? String)
    }

    /// Accepts only a UUID, so an empty or unexpanded build setting never becomes a token.
    nonisolated static func appCheckDebugToken(from raw: String?) -> String? {
        guard let token = raw?.trimmingCharacters(in: .whitespacesAndNewlines), UUID(uuidString: token) != nil else { return nil }
        return token
    }

    /// Points every backend SDK at the local Firebase Emulator Suite when
    /// LOCIAR_EMULATOR_HOST is set (see Config/Local.xcconfig.example). Ports must match
    /// firebase.json's "emulators" block. Debug-only: never compiled into release builds.
    private func connectEmulatorsIfConfigured(functionsRegion: String) {
        guard let host = emulatorHost, !host.isEmpty else { return }
        let permitsDemoHTTP = Self.permitsDemoEmulatorHTTP(
            settings: firebase, host: host,
            optedIn: ProcessInfo.processInfo.environment["LOCIAR_DEMO_EMULATOR_HTTP"] == "1"
        )
        Auth.auth().useEmulator(withHost: host, port: 9099)
        let firestore = Firestore.firestore()
        firestore.useEmulator(withHost: host, port: Self.emulatorFirestorePort())
        if permitsDemoHTTP {
            // useEmulator changes only the host in Firebase 12.19. The local suite
            // serves plaintext; keep this opt-in limited to synthetic demo credentials.
            let settings = firestore.settings
            settings.isSSLEnabled = false
            settings.cacheSettings = MemoryCacheSettings()
            firestore.settings = settings
        }
        Storage.storage().useEmulator(withHost: host, port: 9199)
        let functions = Functions.functions(region: functionsRegion)
        functions.useEmulator(withHost: host, port: 5001)
        // Firebase 12.19 blocks credentialed HTTP to a LAN host. Its DEBUG-only emulator
        // opt-in is allowed solely for our disposable demo project and synthetic identifiers.
        // No production Auth/App Check/FCM credentials may use this test transport.
        functions.allowInsecureTokenAttachment = permitsDemoHTTP
    }

    /// Firestore emulator port. 8080 by default (firebase.json); a test run can move it when another
    /// local service already holds 8080 (LOCIAR_EMULATOR_FIRESTORE_PORT build setting).
    nonisolated static func emulatorFirestorePort(bundle: Bundle = .main) -> Int {
        emulatorPort(from: bundle.object(forInfoDictionaryKey: "LOCIAR_EMULATOR_FIRESTORE_PORT") as? String) ?? 8080
    }

    nonisolated static func emulatorPort(from raw: String?) -> Int? {
        guard let raw, let port = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)), (1024...65535).contains(port) else { return nil }
        return port
    }

    nonisolated static func permitsDemoEmulatorHTTP(settings: FirebaseSettings?, host: String?, optedIn: Bool) -> Bool {
        guard optedIn, let settings, let host,
              settings.projectID == "demo-lociar",
              settings.apiKey == "AIza" + String(repeating: "A", count: 35),
              settings.googleAppID == "1:123456789012:ios:abcdef0123456789",
              settings.gcmSenderID == "123456789012",
              settings.storageBucket == "demo-lociar.firebasestorage.app",
              settings.functionsRegion == "us-central1" else { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { UInt8($0) }
        guard octets.count == 4, zip(parts, octets).allSatisfy({ String($0.1) == $0.0 }) else { return false }
        return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
    }
#endif
}

/// App Attest in release builds with DeviceCheck fallback for devices or environments
/// that do not support App Attest.
final class LociAppCheckProviderFactory: NSObject, AppCheckProviderFactory {
    func createProvider(with app: FirebaseApp) -> AppCheckProvider? {
        if #available(iOS 14.0, *) {
            return AppAttestProvider(app: app) ?? DeviceCheckProvider(app: app)
        } else {
            return DeviceCheckProvider(app: app)
        }
    }
}
