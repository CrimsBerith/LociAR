import AuthenticationServices
import CryptoKit
import Foundation
import OSLog
@preconcurrency import FirebaseAuth
@preconcurrency import FirebaseFirestore
@preconcurrency import FirebaseFunctions
@preconcurrency import FirebaseStorage
import UIKit

protocol AuthRepository: Sendable {
    func currentUser() async -> LociUser?
    /// A returning member from the session persisted on this device, without any network call;
    /// `currentUser()` still re-validates and hydrates it.
    func cachedSessionUser() async -> LociUser?
    func sessionChanges() async -> AsyncStream<LociUser?>
    func signIn(email: String, password: String) async throws -> LociUser
    func signInAnonymously() async throws -> LociUser
    func signUp(email: String, password: String, redirectTo: URL) async throws -> AuthSignUpResult
    func requestPasswordReset(email: String, redirectTo: URL) async throws
    func updatePassword(_ password: String) async throws -> LociUser
    func updateProfile(handle: String, avatar: AvatarChoice, bio: String?) async throws -> LociUser
    func resendVerificationEmail(email: String) async throws
    func sendMagicLink(email: String, redirectTo: URL) async throws
    func verifyEmailOTP(email: String, code: String) async throws -> LociUser
    func completeAuthCallback(_ url: URL) async throws -> LociUser?
    func signInWithApple(identityToken: String, nonce: String?, fullName: String?) async throws -> LociUser
    func signInWithGoogle(idToken: String, accessToken: String) async throws -> LociUser
    func signOut() async
    func accountDeletionMethod() async throws -> AccountDeletionMethod
    func deleteAccount(password: String?, expectedUserID: UUID) async throws
}

extension AuthRepository {
    func cachedSessionUser() async -> LociUser? { nil }
    func signInAnonymously() async throws -> LociUser { throw AuthFlowError.unsupported }
    func signInWithGoogle(idToken: String, accessToken: String) async throws -> LociUser { throw AuthFlowError.unsupported }
    func updateProfile(handle: String, avatar: AvatarChoice) async throws -> LociUser {
        try await updateProfile(handle: handle, avatar: avatar, bio: nil)
    }
}

/// Explicit consent to the privacy policy and community rules (App Store guideline 1.2):
/// the sign-in screen requires the checkbox before creating or using an account, and
/// `ensureProfile` stores the accepted version server-side.
enum TermsConsent {
    /// Date of the current privacy policy / terms (admin/app/legal-entity.ts).
    nonisolated static let currentVersion = "2026-10-04"
    nonisolated static let storageKey = "terms_accepted_version"

    nonisolated static var isAccepted: Bool { UserDefaults.standard.string(forKey: storageKey) == currentVersion }
    nonisolated static var acceptedVersion: String? { isAccepted ? currentVersion : nil }
}

struct AuthSignUpResult: Sendable {
    let user: LociUser
    let requiresEmailConfirmation: Bool
}

enum AccountDeletionMethod: Equatable, Sendable {
    case apple
    case google
    case password
    case anonymous

    static func resolve(providerIDs: [String], email: String?, googleAvailable: Bool = GoogleOAuthClient.configured != nil) throws -> Self {
        // Linked Apple accounts must also revoke the Apple grant.
        if providerIDs.contains("apple.com") { return .apple }
        if providerIDs.contains("google.com"), googleAvailable { return .google }
        if providerIDs.contains("password"), let email, !email.isEmpty { return .password }
        throw AuthFlowError.unsupported
    }
}

enum AuthFlowError: LocalizedError, Sendable {
    case emailNotVerified
    case notSignedIn
    case unsupported
    case invalidHandle
    case handleTaken
    case handleNotAllowed
    case handleCooldown
    case reauthRequired
    case invalidPhoto
    case photoRateLimited
    case appleReauthenticationRequired
    case appleRevocationFailed
    case passwordRequired
    case invalidDeletionCredential
    case reauthenticationCancelled
    case deletionPending
    case bioTooLong
    /// Apple or Google returned an email that already belongs to another sign-in method ("link accounts that
    /// use the same email" in Firebase Auth). The credential is kept; signing in to that account links it.
    case accountExists(provider: String, email: String?)
    case googleReauthenticationRequired
    case emailRateLimited

    var errorDescription: String? {
        switch self {
        case .emailNotVerified:
            String(localized: "E-posta adresin henüz doğrulanmadı. Gelen kutundaki bağlantıya dokunduktan sonra tekrar giriş yap.")
        case .notSignedIn:
            String(localized: "Oturum bulunamadı. Lütfen tekrar giriş yap.")
        case .unsupported:
            String(localized: "Bu giriş yöntemi artık desteklenmiyor. E-posta ve şifre ya da Apple ile giriş yap.")
        case .invalidHandle:
            String(localized: "Kullanıcı adı 3–30 karakter olmalı; yalnızca küçük harf, rakam, alt çizgi ve nokta içerebilir.")
        case .handleTaken:
            String(localized: "Bu kullanıcı adı başka biri tarafından kullanılıyor. Farklı bir ad dene.")
        case .handleNotAllowed:
            String(localized: "Bu kullanıcı adı kullanılamaz. Farklı bir ad dene.")
        case .handleCooldown:
            String(localized: "Kullanıcı adını en fazla 30 günde bir değiştirebilirsin.")
        case .reauthRequired:
            String(localized: "Güvenlik için hesabı silmeden önce yeniden doğrulama gerekiyor.")
        case .invalidPhoto:
            String(localized: "Fotoğraf hazırlanamadı. Farklı bir fotoğraf dene.")
        case .photoRateLimited:
            String(localized: "Çok sık fotoğraf yükledin. Bir saat sonra tekrar dene.")
        case .appleReauthenticationRequired:
            String(localized: "Hesabı silmek için Apple ile yeniden doğrulama gerekiyor.")
        case .appleRevocationFailed:
            String(localized: "Apple oturum izni geri alınamadı, hesabın silinmedi. Biraz sonra tekrar dene.")
        case .passwordRequired:
            String(localized: "Hesabı silmek için mevcut parolanı gir.")
        case .invalidDeletionCredential:
            String(localized: "Kimlik doğrulanamadı. Hesabın silinmedi; bilgilerini kontrol et.")
        case .reauthenticationCancelled:
            String(localized: "Kimlik doğrulama iptal edildi. Hesabın silinmedi.")
        case .deletionPending:
            String(localized: "Silme isteğiniz alındı. İşlem arka planda tamamlanacak.")
        case .bioTooLong:
            String(localized: "Hakkında metni çok uzun. Kısaltıp tekrar dene.")
        case .emailRateLimited:
            String(localized: "Kısa sürede çok fazla e-posta istendi. Biraz sonra tekrar dene.")
        case .accountExists(let provider, let email):
            email.map { String(localized: "\($0) adresiyle zaten bir hesabın var. O hesaba daha önce kullandığın yöntemle giriş yap; \(provider) ile girişin bu hesaba bağlanır.") }
                // With no email to match, the credential is not kept (pendingLinkMatches), so nothing is promised.
                ?? String(localized: "Bu e-postayla zaten bir hesabın var. O hesaba daha önce kullandığın yöntemle giriş yap.")
        case .googleReauthenticationRequired:
            String(localized: "Hesabı silmek için Google ile yeniden doğrulama gerekiyor.")
        }
    }
}

/// Firebase Authentication. A Firebase session whose email is not verified yet is kept
/// (so verification mail can be re-sent) but is never surfaced to the app as signed in.
final class FirebaseAuthRepository: AuthRepository, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.khankartal.lociar", category: "auth")
    private let callables: CallableClient
    private let userCacheLock = NSLock()
    private var hydratedUsers: [String: LociUser] = [:]
    private var hydratedAt: [String: TimeInterval] = [:]
    private var hydratedTerms: [String: String] = [:]
    /// Apple or Google credential refused because its email already has another sign-in method; linked after
    /// that account signs in (memory only, this launch).
    private var pendingLink: (credential: AuthCredential, email: String?)?

    init(functionsRegion: String) {
        callables = CallableClient(region: functionsRegion)
    }

    /// Firebase uid whose profile `ensureProfile` last established on this device. Only that account
    /// opens from the persisted session before the launch re-validation answers (its token already
    /// carries the luid claim).
    nonisolated static let establishedUIDKey = "auth_established_uid"

    func cachedSessionUser() async -> LociUser? {
        guard let user = Auth.auth().currentUser, Self.isVerified(user),
              UserDefaults.standard.string(forKey: Self.establishedUIDKey) == user.uid else { return nil }
        return userCacheLock.withLock { hydratedUsers[user.uid] } ?? Self.domainUser(user)
    }

    private struct EnsureProfileResponse: Decodable, Sendable {
        let luid: String
        let handle: String
        let avatarURL: String?
        let avatarPreset: String?
        let bio: String?
        let claimsUpdated: Bool
    }

    private struct EnsureProfilePayload: Encodable, Sendable {
        let userId: String
        let displayName: String?
        /// Accepted terms version (consent checkbox); stored server-side by ensureProfile.
        let termsVersion: String?
    }

    nonisolated private static func isVerified(_ user: User) -> Bool {
        if user.isAnonymous { return false }
        if user.isEmailVerified { return true }
        return user.providerData.contains { $0.providerID == "apple.com" }
    }

    nonisolated private static func domainUser(_ user: User, handle: String? = nil, avatarURL: URL? = nil, bio: String? = nil) -> LociUser {
        let fallbackHandle = user.email?.components(separatedBy: "@").first ?? "loci"
        // Auth's photoURL is deliberately ignored: only server-screened avatars are shown.
        return LociUser(
            id: FirebaseIdentity.luid(forFirebaseUID: user.uid),
            handle: user.isAnonymous ? String(localized: "Anonim") : handle ?? user.displayName.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackHandle,
            avatarURL: avatarURL,
            email: user.email,
            role: user.isAnonymous ? "anonymous" : "user",
            bio: bio
        )
    }

    /// Server-authoritative profile bootstrap: the `ensureProfile` callable creates
    /// `profiles/{luid}` + `users_private/{luid}` and sets the `luid` custom claim that
    /// Firestore/Storage rules rely on. Clients can never write these documents directly.
    private func establish(_ user: User, displayName: String? = nil) async throws -> LociUser {
        try Self.assertSession(user)
        let response: EnsureProfileResponse = try await callables.call(
            "ensureProfile",
            payload: EnsureProfilePayload(userId: FirebaseIdentity.key(FirebaseIdentity.luid(forFirebaseUID: user.uid)), displayName: displayName, termsVersion: TermsConsent.acceptedVersion)
        )
        if response.claimsUpdated {
            _ = try await user.getIDTokenResult(forcingRefresh: true)
        }
        try Self.assertSession(user)
        // ensureProfile returns the profile its transaction just read; a second Firestore read of the
        // same document here only delayed every launch (28 Nov 2026).
        let avatar = await AvatarReference.resolve(avatarURL: response.avatarURL, preset: response.avatarPreset)
        try Self.assertSession(user)
        if user.displayName != response.handle {
            let change = user.createProfileChangeRequest()
            change.displayName = response.handle
            try? await change.commitChanges()
        }
        let hydrated = Self.domainUser(user, handle: response.handle, avatarURL: avatar, bio: response.bio)
        userCacheLock.withLock {
            hydratedUsers[user.uid] = hydrated
            hydratedAt[user.uid] = ProcessInfo.processInfo.systemUptime
            hydratedTerms[user.uid] = TermsConsent.acceptedVersion ?? ""
        }
        UserDefaults.standard.set(user.uid, forKey: Self.establishedUIDKey)
        return hydrated
    }

    /// ensureProfile refused this account itself (deleted, or deletion in progress). Network and other
    /// transient failures keep the offline fallback to the cached profile.
    nonisolated static func refusesAccount(_ error: Error) -> Bool {
        guard let rejection = error as? BackendCallError else { return false }
        return rejection.isPermissionDenied && rejection.reason != "session_changed"
    }

    nonisolated private static func assertSession(_ user: User) throws {
        try Task.checkCancellation()
        guard Auth.auth().currentUser?.uid == user.uid else { throw AuthFlowError.notSignedIn }
    }

    func currentUser() async -> LociUser? {
        guard let user = Auth.auth().currentUser else { return nil }
        try? await user.reload()
        guard let refreshed = Auth.auth().currentUser, refreshed.uid == user.uid, Self.isVerified(refreshed) else { return nil }
        do {
            return try await establish(refreshed)
        } catch where Self.refusesAccount(error) {
            // A deleted or deleting account must not continue on the cached profile.
            return nil
        } catch {}
        // Offline launch: fall back to cached Auth profile; claims are refreshed on next launch.
        guard Auth.auth().currentUser?.uid == refreshed.uid else { return nil }
        return userCacheLock.withLock { hydratedUsers[refreshed.uid] } ?? Self.domainUser(refreshed)
    }

    func sessionChanges() async -> AsyncStream<LociUser?> {
        AsyncStream { continuation in
            let box = ListenerBox()
            box.handle = Auth.auth().addStateDidChangeListener { _, user in
                guard let user else {
                    box.replaceTask(nil)
                    continuation.yield(nil)
                    return
                }
                box.replaceTask(nil)
                guard Self.isVerified(user) else { continuation.yield(nil); return }
                box.replaceTask(self.userStateTask(user, continuation: continuation))
            }
            continuation.onTermination = { _ in
                box.replaceTask(nil)
                if let handle = box.handle { Auth.auth().removeStateDidChangeListener(handle) }
            }
        }
    }

    private func userStateTask(_ user: User, continuation: AsyncStream<LociUser?>.Continuation) -> Task<Void, Never> {
        Task {
            // bootstrap() has just established this user before installing the listener.
            // Its initial callback need not repeat the callable and its server writes.
            let recent = userCacheLock.withLock { () -> LociUser? in
                guard let cached = hydratedUsers[user.uid], let at = hydratedAt[user.uid],
                      ProcessInfo.processInfo.systemUptime - at < 30 * 60,
                      hydratedTerms[user.uid] == (TermsConsent.acceptedVersion ?? ""),
                      cached.isAnonymousAccount == user.isAnonymous else { return nil }
                return cached
            }
            if let recent, !Task.isCancelled, Auth.auth().currentUser?.uid == user.uid {
                continuation.yield(recent)
                return
            }
            let hydrated: LociUser?
            do {
                hydrated = try await establish(user)
            } catch where Self.refusesAccount(error) {
                guard !Task.isCancelled, Auth.auth().currentUser?.uid == user.uid else { return }
                continuation.yield(nil)
                return
            } catch {
                hydrated = nil
            }
            guard !Task.isCancelled, Auth.auth().currentUser?.uid == user.uid else { return }
            continuation.yield(hydrated ?? userCacheLock.withLock { hydratedUsers[user.uid] } ?? Self.domainUser(user))
        }
    }

    func signIn(email: String, password: String) async throws -> LociUser {
        let result = try await Auth.auth().signIn(withEmail: email, password: password)
        let user = result.user
        guard Self.isVerified(user) else {
            try? await sendVerificationEmail(to: user)
            throw AuthFlowError.emailNotVerified
        }
        await linkPending(to: user)
        return try await establish(user)
    }

    /// Links the Apple or Google credential kept from a refused sign-in when the account that just signed in
    /// has the same email. A failure only means the next attempt asks again.
    private func linkPending(to user: User) async {
        guard let pending = userCacheLock.withLock({ pendingLink }) else { return }
        // Only an account with the same email gets the credential. An unknown email (Firebase and the token both
        // left it out) never links, or it would join whichever account signs in next on this device.
        guard AppleSignInFailure.pendingLinkMatches(pendingEmail: pending.email, accountEmail: user.email) else { return }
        userCacheLock.withLock { pendingLink = nil }
        let provider = pending.credential.provider
        guard !user.providerData.contains(where: { $0.providerID == provider }) else { return }
        do { _ = try await user.link(with: pending.credential) }
        catch { Self.logger.error("provider_link_failed:\(provider, privacy: .public):\((error as NSError).code, privacy: .public)") }
    }

    func signInAnonymously() async throws -> LociUser {
        throw AuthFlowError.unsupported
    }

    func signUp(email: String, password: String, redirectTo: URL) async throws -> AuthSignUpResult {
        _ = redirectTo // Firebase hosts the verification page; no deep link is needed.
        let result: AuthDataResult
        if let anonymous = Auth.auth().currentUser, anonymous.isAnonymous {
            result = try await anonymous.link(with: EmailAuthProvider.credential(withEmail: email, password: password))
        } else {
            result = try await Auth.auth().createUser(withEmail: email, password: password)
        }
        // The account exists now; a refused email is re-sent from the verification notice.
        try? await sendVerificationEmail(to: result.user)
        return AuthSignUpResult(user: Self.domainUser(result.user), requiresEmailConfirmation: true)
    }

    func requestPasswordReset(email: String, redirectTo: URL) async throws {
        _ = redirectTo // The link opens locidrop.com/account, where the user chooses a new password.
        struct Payload: Encodable { let kind = "password_reset"; let email: String; let lang: String }
        do {
            let _: AccountEmailResponse = try await callables.call("sendAccountEmail", payload: Payload(email: email, lang: Self.emailLanguage))
        } catch let error as BackendCallError where error.reason == "rate_limited" {
            throw AuthFlowError.emailRateLimited
        } catch {
            // A server without sendAccountEmail yet, or one that cannot send: Firebase's own email still arrives.
            try await Auth.auth().sendPasswordReset(withEmail: email)
        }
    }

    private struct AccountEmailResponse: Decodable { let ok: Bool }

    /// The app language decides the language of LociDrop's own account emails (functions/src/accountEmailTemplate.ts).
    nonisolated private static var emailLanguage: String { Bundle.main.preferredLocalizations.first ?? "en" }

    /// LociDrop's branded verification email (sendAccountEmail); Firebase's own email if the server cannot send it.
    private func sendVerificationEmail(to user: User) async throws {
        struct Payload: Encodable { let kind = "verify_email"; let lang: String }
        do {
            let _: AccountEmailResponse = try await callables.call("sendAccountEmail", payload: Payload(lang: Self.emailLanguage))
        } catch let error as BackendCallError where error.reason == "rate_limited" {
            throw AuthFlowError.emailRateLimited
        } catch {
            try await user.sendEmailVerification()
        }
    }

    func updatePassword(_ password: String) async throws -> LociUser {
        guard let user = Auth.auth().currentUser else { throw AuthFlowError.notSignedIn }
        try await user.updatePassword(to: password)
        return Self.domainUser(user)
    }

    /// Handles change through the `updateHandle` callable (server-side uniqueness). Presets are
    /// written directly (rules allow only the preset list); photos go to `avatars/<luid>/pending/`
    /// and appear once the server has screened them.
    func updateProfile(handle: String, avatar: AvatarChoice, bio: String? = nil) async throws -> LociUser {
        guard let user = Auth.auth().currentUser else { throw AuthFlowError.notSignedIn }
        let clean = handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(with: Locale(identifier: "en_US_POSIX"))
        guard clean.range(of: "^[a-z0-9_.]{3,30}$", options: .regularExpression) != nil else {
            throw AuthFlowError.invalidHandle
        }
        let luid = FirebaseIdentity.key(FirebaseIdentity.luid(forFirebaseUID: user.uid))

        if clean != user.displayName {
            struct Payload: Encodable, Sendable { let userId: String; let handle: String }
            struct Response: Decodable, Sendable { let handle: String }
            do {
                let _: Response = try await callables.call("updateHandle", payload: Payload(userId: luid, handle: clean))
            } catch BackendCallError.rejected(let code, _, let reason) where reason == "handle_taken" || code == FunctionsErrorCode.alreadyExists.rawValue {
                throw AuthFlowError.handleTaken
            } catch BackendCallError.rejected(_, _, let reason) where reason == "handle_reserved" || reason == "handle_not_allowed" {
                throw AuthFlowError.handleNotAllowed
            } catch BackendCallError.rejected(_, _, let reason) where reason == "handle_cooldown" {
                throw AuthFlowError.handleCooldown
            }
        }

        try Self.assertSession(user)
        var profileUpdates: [String: Any] = [
            "updated_at": FieldValue.serverTimestamp()
        ]
        if let bio {
            let cleanBio = bio.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ProfileTextPolicy.length(cleanBio) <= ProfileTextPolicy.bioLimit else { throw AuthFlowError.bioTooLong }
            profileUpdates["bio"] = cleanBio.isEmpty ? NSNull() : cleanBio
        }
        switch avatar {
        case .unchanged:
            if profileUpdates.count > 1 {
                try await Firestore.firestore().collection("profiles").document(luid).updateData(profileUpdates)
            }
        case .preset(let name):
            guard AvatarReference.presets.contains(name) else { throw AuthFlowError.invalidPhoto }
            profileUpdates["avatar_preset"] = name
            profileUpdates["avatar_url"] = NSNull()
            try await Firestore.firestore().collection("profiles").document(luid).updateData(profileUpdates)
        case .photo(let data):
            if profileUpdates.count > 1 {
                try await Firestore.firestore().collection("profiles").document(luid).updateData(profileUpdates)
            }
            guard let jpeg = AvatarReference.preparedJPEG(from: data) else { throw AuthFlowError.invalidPhoto }
            // Every upload needs a slot from the server (hourly quota); Storage rules check it.
            struct EmptyPayload: Encodable, Sendable { let userId: String }
            struct SlotResponse: Decodable, Sendable { let objectId: String }
            let slot: SlotResponse
            do {
                slot = try await callables.call("beginAvatarUpload", payload: EmptyPayload(userId: luid))
            } catch BackendCallError.rejected(_, _, let reason) where reason == "rate_limited" {
                throw AuthFlowError.photoRateLimited
            }
            try Self.assertSession(user)
            let metadata = StorageMetadata()
            metadata.contentType = "image/jpeg"
            let path = "avatars/\(luid)/pending/\(slot.objectId).jpg"
            _ = try await Storage.storage().reference(withPath: path).putDataAsync(jpeg, metadata: metadata)
            // Screening runs server-side in a callable (no Storage trigger / extra IAM needed).
            struct ScreenPayload: Encodable, Sendable { let userId: String; let objectId: String }
            struct ScreenResponse: Decodable, Sendable { let status: String }
            let screened: ScreenResponse = try await callables.call("screenAvatar", payload: ScreenPayload(userId: luid, objectId: slot.objectId))
            if screened.status == "rejected" { throw AuthFlowError.invalidPhoto }
        }
        try Self.assertSession(user)
        return try await establish(user)
    }

    func resendVerificationEmail(email: String) async throws {
        guard let user = Auth.auth().currentUser,
              user.email?.caseInsensitiveCompare(email) == .orderedSame else { throw AuthFlowError.notSignedIn }
        try await sendVerificationEmail(to: user)
    }

    func sendMagicLink(email: String, redirectTo: URL) async throws { throw AuthFlowError.unsupported }

    func verifyEmailOTP(email: String, code: String) async throws -> LociUser { throw AuthFlowError.unsupported }

    func completeAuthCallback(_ url: URL) async throws -> LociUser? {
        // Legacy lociar:// auth links are no longer issued; keep whatever session exists.
        await currentUser()
    }

    func signInWithApple(identityToken: String, nonce: String?, fullName: String?) async throws -> LociUser {
        let credential = OAuthProvider.appleCredential(withIDToken: identityToken, rawNonce: nonce, fullName: nil)
        let result: AuthDataResult
        if let anonymous = Auth.auth().currentUser, anonymous.isAnonymous {
            do {
                result = try await anonymous.link(with: credential)
            } catch let error as NSError where AppleSignInFailure.isCredentialAlreadyInUse(error) {
                // This Apple ID already has an account (a guest session from an older build is still on
                // the device): sign in to that account instead of failing. Firebase hands back a fresh
                // credential, because the Apple token was consumed by the link attempt.
                let existing = error.userInfo[AuthErrors.userInfoUpdatedCredentialKey] as? AuthCredential ?? credential
                result = try await signInKeepingLink(existing, providerName: "Apple", tokenEmail: AppleSignInFailure.email(inIdentityToken: identityToken))
            }
        } else { result = try await signInKeepingLink(credential, providerName: "Apple", tokenEmail: AppleSignInFailure.email(inIdentityToken: identityToken)) }
        await linkPending(to: result.user)
        let name = fullName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await establish(result.user, displayName: (name?.isEmpty ?? true) ? nil : name)
    }

    func signInWithGoogle(idToken: String, accessToken: String) async throws -> LociUser {
        let credential = GoogleAuthProvider.credential(withIDToken: idToken, accessToken: accessToken)
        let tokenEmail = AppleSignInFailure.email(inIdentityToken: idToken)
        let result: AuthDataResult
        if let anonymous = Auth.auth().currentUser, anonymous.isAnonymous {
            do {
                result = try await anonymous.link(with: credential)
            } catch let error as NSError where AppleSignInFailure.isCredentialAlreadyInUse(error) {
                let existing = error.userInfo[AuthErrors.userInfoUpdatedCredentialKey] as? AuthCredential ?? credential
                result = try await signInKeepingLink(existing, providerName: "Google", tokenEmail: tokenEmail)
            }
        } else { result = try await signInKeepingLink(credential, providerName: "Google", tokenEmail: tokenEmail) }
        await linkPending(to: result.user)
        return try await establish(result.user)
    }

    /// Firebase refuses an Apple or Google sign-in whose email already belongs to another sign-in method (17012).
    /// Keep the credential it hands back and ask the person to sign in to that account; the next successful
    /// sign-in with the same email links it. With email enumeration protection Firebase may leave the email
    /// out of the error, so the email in the identity token is the fallback.
    private func signInKeepingLink(_ credential: AuthCredential, providerName: String, tokenEmail: String?) async throws -> AuthDataResult {
        do { return try await Auth.auth().signIn(with: credential) }
        catch let error as NSError where AppleSignInFailure.isAccountExists(error) {
            let email = error.userInfo[AuthErrors.userInfoEmailKey] as? String ?? tokenEmail
            if let updated = error.userInfo[AuthErrors.userInfoUpdatedCredentialKey] as? AuthCredential {
                userCacheLock.withLock { pendingLink = (updated, email) }
            }
            throw AuthFlowError.accountExists(provider: providerName, email: email)
        }
    }

    func signOut() async {
        userCacheLock.withLock { hydratedUsers.removeAll(); hydratedAt.removeAll(); hydratedTerms.removeAll(); pendingLink = nil }
        UserDefaults.standard.removeObject(forKey: Self.establishedUIDKey)
        try? Auth.auth().signOut()
    }

    @MainActor
    func accountDeletionMethod() async throws -> AccountDeletionMethod {
        guard let user = Auth.auth().currentUser else { throw AuthFlowError.notSignedIn }
        return user.isAnonymous ? .anonymous : try AccountDeletionMethod.resolve(providerIDs: user.providerData.map(\.providerID), email: user.email)
    }

    @MainActor
    func deleteAccount(password: String?, expectedUserID: UUID) async throws {
        guard let user = Auth.auth().currentUser else { throw AuthFlowError.notSignedIn }
        guard FirebaseIdentity.luid(forFirebaseUID: user.uid) == expectedUserID else { throw AuthFlowError.notSignedIn }
        let method: AccountDeletionMethod = user.isAnonymous ? .anonymous : try AccountDeletionMethod.resolve(providerIDs: user.providerData.map(\.providerID), email: user.email)
        let client = FirebaseAccountDeletionClient(user: user, method: method, callables: callables)
        do { try await AccountDeletionFlow.run(client: client, password: password) }
        catch AuthFlowError.deletionPending {
            if Auth.auth().currentUser?.uid == user.uid { try? Auth.auth().signOut() }
            throw AuthFlowError.deletionPending
        }
        if Auth.auth().currentUser?.uid == user.uid { try? Auth.auth().signOut() }
    }
}

@MainActor
protocol AccountDeletionClient: AnyObject {
    var method: AccountDeletionMethod { get }
    func assertCurrentSession() throws
    func reauthenticate(password: String?) async throws -> String?
    func refreshSession() async throws
    func delete(appleAuthorizationCode: String?) async throws
}

/// No delete request is made until reauthentication and token refresh succeed for the same user.
@MainActor
enum AccountDeletionFlow {
    static func run(client: any AccountDeletionClient, password: String?) async throws {
        try client.assertCurrentSession()
        if client.method == .password, password?.isEmpty != false { throw AuthFlowError.passwordRequired }
        try Task.checkCancellation()
        let appleCode = try await client.reauthenticate(password: password)
        try Task.checkCancellation()
        try client.assertCurrentSession()
        try await client.refreshSession()
        try Task.checkCancellation()
        try client.assertCurrentSession()
        try await client.delete(appleAuthorizationCode: appleCode)
    }
}

@MainActor
private final class FirebaseAccountDeletionClient: AccountDeletionClient {
    private let user: User
    let method: AccountDeletionMethod
    private let callables: CallableClient
    init(user: User, method: AccountDeletionMethod, callables: CallableClient) {
        self.user = user; self.method = method; self.callables = callables
    }

    func assertCurrentSession() throws {
        guard Auth.auth().currentUser?.uid == user.uid else { throw AuthFlowError.notSignedIn }
    }

    func reauthenticate(password: String?) async throws -> String? {
        let credential: AuthCredential
        let appleCode: String?
        switch method {
        case .anonymous:
            try assertCurrentSession()
            guard user.isAnonymous else { throw AuthFlowError.notSignedIn }
            return nil
        case .apple:
            let authorization = try await AppleReauthenticator.credential()
            try Task.checkCancellation()
            try assertCurrentSession()
            credential = OAuthProvider.appleCredential(withIDToken: authorization.identityToken, rawNonce: authorization.rawNonce, fullName: nil)
            appleCode = authorization.authorizationCode
        case .google:
            guard let client = GoogleOAuthClient.configured else { throw AuthFlowError.googleReauthenticationRequired }
            let tokens: GoogleTokens
            do { tokens = try await GoogleWebSignIn.tokens(client: client, loginHint: user.email) }
            catch GoogleSignInError.cancelled { throw AuthFlowError.reauthenticationCancelled }
            catch is CancellationError { throw AuthFlowError.reauthenticationCancelled }
            catch { throw AuthFlowError.googleReauthenticationRequired }
            try Task.checkCancellation()
            try assertCurrentSession()
            credential = GoogleAuthProvider.credential(withIDToken: tokens.idToken, accessToken: tokens.accessToken)
            appleCode = nil
        case .password:
            guard let email = user.email, let password, !password.isEmpty else { throw AuthFlowError.passwordRequired }
            credential = EmailAuthProvider.credential(withEmail: email, password: password)
            appleCode = nil
        }
        do { _ = try await user.reauthenticate(with: credential) }
        catch {
            let code = AuthErrorCode(rawValue: (error as NSError).code)
            if code == .wrongPassword || code == .invalidCredential || code == .userMismatch {
                throw AuthFlowError.invalidDeletionCredential
            }
            throw error
        }
        return appleCode
    }

    func refreshSession() async throws { _ = try await user.getIDTokenResult(forcingRefresh: true) }

    func delete(appleAuthorizationCode: String?) async throws {
        struct Response: Decodable, Sendable { let ok: Bool }
        struct Payload: Encodable, Sendable { let appleAuthorizationCode: String?; let userId: String }
        let response: Response
        do {
            response = try await callables.call("deleteAccount", payload: Payload(
                appleAuthorizationCode: appleAuthorizationCode, userId: FirebaseIdentity.luid(forFirebaseUID: user.uid).uuidString.lowercased()
            ), timeout: 300)
        } catch BackendCallError.rejected(_, _, let reason) where reason == "reauth_required" {
            throw AuthFlowError.reauthRequired
        } catch BackendCallError.rejected(_, _, let reason) where reason == "apple_revoke_failed" || reason == "apple_revoke_unavailable" {
            throw AuthFlowError.appleRevocationFailed
        } catch BackendCallError.rejected(_, _, let reason) where reason == "deletion_pending" {
            throw AuthFlowError.deletionPending
        }
        guard response.ok else { throw BackendCallError.invalidResponse }
    }
}

private final class ListenerBox: @unchecked Sendable {
    var handle: AuthStateDidChangeListenerHandle?
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    func replaceTask(_ next: Task<Void, Never>?) {
        lock.withLock { task?.cancel(); task = next }
    }
}

struct AppleReauthenticationCredential: Sendable {
    let identityToken: String
    let rawNonce: String
    let authorizationCode: String
}

enum AppleAuthorizationNonce {
    static func make() -> String {
        let characters = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-._")
        var generator = SystemRandomNumberGenerator()
        return String((0..<32).map { _ in characters.randomElement(using: &generator) ?? "a" })
    }
    static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// A single Apple response supplies the nonce-bound Firebase credential and revocation code.
@MainActor
final class AppleReauthenticator: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var continuation: CheckedContinuation<AppleReauthenticationCredential, Error>?
    private static var active: AppleReauthenticator?
    private let nonce = AppleAuthorizationNonce.make()
    private var controller: ASAuthorizationController?

    static func credential() async throws -> AppleReauthenticationCredential {
        try Task.checkCancellation()
        guard active == nil else { throw AuthFlowError.appleReauthenticationRequired }
        let reauthenticator = AppleReauthenticator()
        active = reauthenticator
        defer { active = nil }
        return try await reauthenticator.run()
    }

    private func run() async throws -> AppleReauthenticationCredential {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let request = ASAuthorizationAppleIDProvider().createRequest()
                request.requestedScopes = []
                request.nonce = AppleAuthorizationNonce.hash(nonce)
                let controller = ASAuthorizationController(authorizationRequests: [request])
                self.controller = controller
                controller.delegate = self
                controller.presentationContextProvider = self
                controller.performRequests()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.continuation?.resume(throwing: CancellationError())
                self?.continuation = nil
                self?.controller = nil
                AppleReauthenticator.active = nil
            }
        }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        let credential = authorization.credential as? ASAuthorizationAppleIDCredential
        let code = credential?.authorizationCode.flatMap { String(data: $0, encoding: .utf8) }
        let token = credential?.identityToken.flatMap { String(data: $0, encoding: .utf8) }
        Task { @MainActor in
            if let code, !code.isEmpty, let token, !token.isEmpty {
                self.continuation?.resume(returning: AppleReauthenticationCredential(identityToken: token, rawNonce: self.nonce, authorizationCode: code))
            }
            else { self.continuation?.resume(throwing: AuthFlowError.appleReauthenticationRequired) }
            self.continuation = nil
            self.controller = nil
        }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        let cancelled = (error as? ASAuthorizationError)?.code == .canceled
        Task { @MainActor in
            self.continuation?.resume(throwing: cancelled ? AuthFlowError.reauthenticationCancelled : AuthFlowError.appleReauthenticationRequired)
            self.continuation = nil
            self.controller = nil
        }
    }

    nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }
}

actor UnavailableAuthRepository: AuthRepository {
    private var missing: Error { AppConfiguration.ConfigurationError.missingBackendConfiguration }
    func currentUser() async -> LociUser? { nil }
    func sessionChanges() async -> AsyncStream<LociUser?> { AsyncStream { $0.finish() } }
    func signIn(email: String, password: String) async throws -> LociUser { throw missing }
    func signUp(email: String, password: String, redirectTo: URL) async throws -> AuthSignUpResult { throw missing }
    func requestPasswordReset(email: String, redirectTo: URL) async throws { throw missing }
    func updatePassword(_ password: String) async throws -> LociUser { throw missing }
    func updateProfile(handle: String, avatar: AvatarChoice, bio: String? = nil) async throws -> LociUser { throw missing }
    func resendVerificationEmail(email: String) async throws { throw missing }
    func sendMagicLink(email: String, redirectTo: URL) async throws { throw missing }
    func verifyEmailOTP(email: String, code: String) async throws -> LociUser { throw missing }
    func completeAuthCallback(_ url: URL) async throws -> LociUser? { throw missing }
    func signInWithApple(identityToken: String, nonce: String?, fullName: String?) async throws -> LociUser { throw missing }
    func signOut() async {}
    func accountDeletionMethod() async throws -> AccountDeletionMethod { throw missing }
    func deleteAccount(password _: String?, expectedUserID _: UUID) async throws { throw missing }
}

/// Why Apple sign-in failed. Only the short `code` is logged (never a token, email or name); the
/// screen shows `message`, so a failure on a real device can be told apart without a debugger.
enum AppleSignInFailure: Equatable, Sendable {
    case providerDisabled
    case invalidToken
    case network
    case accountDisabled
    case appleUnavailable
    case other(code: String)

    nonisolated static var authErrorDomain: String { AuthErrors.domain }

    nonisolated static func isCredentialAlreadyInUse(_ error: NSError) -> Bool {
        error.domain == authErrorDomain && error.code == 17025
    }

    /// accountExistsWithDifferentCredential: the Apple email already has a password account.
    nonisolated static func isAccountExists(_ error: NSError) -> Bool {
        error.domain == authErrorDomain && error.code == 17012
    }

    nonisolated static func pendingLinkMatches(pendingEmail: String?, accountEmail: String?) -> Bool {
        guard let pendingEmail else { return false }
        return pendingEmail.lowercased() == accountEmail?.lowercased()
    }

    /// The `email` claim of an Apple identity token (a JWT). Read only to match the account to link; Firebase
    /// verifies the token itself. Nil when the token has no email or cannot be read.
    nonisolated static func email(inIdentityToken token: String) -> String? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = claims["email"] as? String, email.contains("@") else { return nil }
        return email
    }

    /// Failures of Apple's own sign-in sheet, before Firebase is reached. Nil when the person cancelled.
    nonisolated static func authorization(_ error: Error) -> AppleSignInFailure? {
        let ns = error as NSError
        guard ns.domain == ASAuthorizationError.errorDomain else { return .other(code: "apple_\(ns.domain)_\(ns.code)") }
        switch ns.code {
        case ASAuthorizationError.canceled.rawValue: return nil
        // 1000: no Apple Account on the device, or the build's signing lacks the Sign in with Apple capability.
        case ASAuthorizationError.unknown.rawValue: return .appleUnavailable
        default: return .other(code: "apple_\(ns.code)")
        }
    }

    nonisolated static func classify(_ error: Error) -> AppleSignInFailure {
        if let backend = error as? BackendCallError {
            switch backend {
            case .rejected(let code, _, let reason): return .other(code: "backend_\(reason ?? String(code))")
            case .invalidResponse: return .other(code: "backend_invalid_response")
            }
        }
        let ns = error as NSError
        guard ns.domain == authErrorDomain else { return .other(code: "\(ns.domain)_\(ns.code)") }
        switch ns.code {
        case 17006: return .providerDisabled       // operationNotAllowed: Apple is off in Firebase Auth
        case 17004, 17094: return .invalidToken    // invalidCredential, missingOrInvalidNonce
        case 17020: return .network
        case 17005: return .accountDisabled
        default: return .other(code: "auth_\(ns.code)")
        }
    }

    nonisolated var code: String {
        switch self {
        case .providerDisabled: "auth_provider_disabled"
        case .invalidToken: "auth_invalid_token"
        case .network: "network"
        case .accountDisabled: "account_disabled"
        case .appleUnavailable: "apple_1000"
        case .other(let code): code
        }
    }

    nonisolated var message: String {
        switch self {
        case .providerDisabled: String(localized: "Apple ile giriş şu anda kapalı. E-posta ile giriş yapabilirsin.")
        case .network: String(localized: "Bağlantı yok. İnternetini kontrol edip tekrar dene.")
        case .accountDisabled: String(localized: "Bu hesap kullanılamıyor. Destek ile iletişime geç.")
        case .appleUnavailable:
            String(localized: "Apple ile giriş başlatılamadı. iPhone'da Ayarlar'ın en üstünde Apple hesabınla giriş yaptığından emin olup tekrar dene. (apple_1000)")
        case .invalidToken, .other:
            String(format: String(localized: "Apple ile giriş şu anda tamamlanamadı. Tekrar dene. (%@)"), code)
        }
    }
}

// MARK: - Sign in with Google

/// The iOS OAuth client used for Sign in with Google. Google's OAuth 2.0 flow for native apps runs in
/// ASWebAuthenticationSession with an authorization code and PKCE; an iOS client has no secret, and its
/// reversed client ID is the redirect scheme, so no Google SDK and no Info.plist URL type are needed.
struct GoogleOAuthClient: Equatable, Sendable {
    let clientID: String

    nonisolated init?(clientID raw: String?) {
        guard let id = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              id.range(of: #"^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$"#, options: .regularExpression) != nil else { return nil }
        clientID = id
    }

    /// `LOCIAR_GOOGLE_CLIENT_ID` from Info.plist (Config/Local.xcconfig); nil when Google is not set up.
    nonisolated static var configured: GoogleOAuthClient? {
        GoogleOAuthClient(clientID: Bundle.main.object(forInfoDictionaryKey: "LOCIAR_GOOGLE_CLIENT_ID") as? String)
    }

    nonisolated var redirectScheme: String {
        "com.googleusercontent.apps." + clientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
    }

    nonisolated var redirectURI: String { "\(redirectScheme):/oauthredirect" }

    nonisolated func authorizationURL(state: String, codeChallenge: String, loginHint: String? = nil) -> URL {
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        var items = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "openid email profile"),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "prompt", value: "select_account"),
        ]
        if let loginHint, !loginHint.isEmpty { items.append(URLQueryItem(name: "login_hint", value: loginHint)) }
        components.queryItems = items
        return components.url!
    }

    /// The code from Google's redirect. A refused consent counts as cancelled; any other error or a
    /// different `state` is refused.
    nonisolated func authorizationCode(from callback: URL, expectedState: String) throws -> String {
        guard callback.scheme?.lowercased() == redirectScheme.lowercased(),
              let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems else {
            throw GoogleSignInError.invalidResponse
        }
        let value = { (name: String) in items.first(where: { $0.name == name })?.value }
        if let error = value("error") {
            throw error == "access_denied" ? GoogleSignInError.cancelled : GoogleSignInError.denied(error)
        }
        guard value("state") == expectedState else { throw GoogleSignInError.stateMismatch }
        guard let code = value("code"), !code.isEmpty else { throw GoogleSignInError.invalidResponse }
        return code
    }

    nonisolated func tokenRequest(code: String, verifier: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_verifier", value: verifier),
        ]
        // URLComponents leaves "+" unescaped; in a form body it would read as a space.
        request.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2b").data(using: .utf8)
        return request
    }

    nonisolated static func tokens(from data: Data) throws -> GoogleTokens {
        struct Response: Decodable { let id_token: String?; let access_token: String? }
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              let idToken = response.id_token, !idToken.isEmpty,
              let accessToken = response.access_token, !accessToken.isEmpty else { throw GoogleSignInError.invalidResponse }
        return GoogleTokens(idToken: idToken, accessToken: accessToken)
    }
}

struct GoogleTokens: Sendable {
    let idToken: String
    let accessToken: String
}

enum GoogleSignInError: Error, Equatable, Sendable {
    case cancelled
    case stateMismatch
    case denied(String)
    case invalidResponse
    case network
}

/// PKCE (RFC 7636) for the Google authorization code.
enum GooglePKCE {
    nonisolated static func verifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        var generator = SystemRandomNumberGenerator()
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        return base64URL(Data(bytes))
    }

    nonisolated static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    nonisolated static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Runs Google's sign-in page in ASWebAuthenticationSession and exchanges the code for tokens.
@MainActor
final class GoogleWebSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static var active: GoogleWebSignIn?
    private var session: ASWebAuthenticationSession?

    static func tokens(client: GoogleOAuthClient, loginHint: String? = nil) async throws -> GoogleTokens {
        try Task.checkCancellation()
        guard active == nil else { throw GoogleSignInError.cancelled }
        let signIn = GoogleWebSignIn()
        active = signIn
        defer { active = nil }
        let verifier = GooglePKCE.verifier(), state = GooglePKCE.verifier()
        let url = client.authorizationURL(state: state, codeChallenge: GooglePKCE.challenge(for: verifier), loginHint: loginHint)
        let callback = try await signIn.present(url, scheme: client.redirectScheme)
        let code = try client.authorizationCode(from: callback, expectedState: state)
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: client.tokenRequest(code: code, verifier: verifier)) }
        catch { throw GoogleSignInError.network }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw GoogleSignInError.invalidResponse }
        return try GoogleOAuthClient.tokens(from: data)
    }

    private func present(_ url: URL, scheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            let completion: @Sendable (URL?, Error?) -> Void = { callback, error in
                if let callback { continuation.resume(returning: callback); return }
                let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                continuation.resume(throwing: cancelled ? GoogleSignInError.cancelled : GoogleSignInError.invalidResponse)
            }
            let session: ASWebAuthenticationSession
            if #available(iOS 17.4, *) {
                session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme), completionHandler: completion)
            } else {
                session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme, completionHandler: completion)
            }
            session.presentationContextProvider = self
            self.session = session
            if !session.start() { continuation.resume(throwing: GoogleSignInError.invalidResponse) }
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }
}

/// Why Google sign-in failed; the screen shows `message` with a short code. Nil means the person cancelled.
enum GoogleSignInFailure: Equatable, Sendable {
    case providerDisabled
    case network
    case accountDisabled
    case other(code: String)

    nonisolated static func classify(_ error: Error) -> GoogleSignInFailure? {
        if let google = error as? GoogleSignInError {
            switch google {
            case .cancelled: return nil
            case .network: return .network
            case .stateMismatch: return .other(code: "google_state")
            case .denied(let reason): return .other(code: "google_\(reason)")
            case .invalidResponse: return .other(code: "google_invalid_response")
            }
        }
        if error is CancellationError { return nil }
        switch AppleSignInFailure.classify(error) {
        case .providerDisabled: return .providerDisabled
        case .network: return .network
        case .accountDisabled: return .accountDisabled
        case .invalidToken: return .other(code: "auth_invalid_token")
        case .appleUnavailable: return .other(code: "apple_1000")
        case .other(let code): return .other(code: code)
        }
    }

    nonisolated var code: String {
        switch self {
        case .providerDisabled: "auth_provider_disabled"
        case .network: "network"
        case .accountDisabled: "account_disabled"
        case .other(let code): code
        }
    }

    nonisolated var message: String {
        switch self {
        case .providerDisabled: String(localized: "Google ile giriş şu anda kapalı. E-posta ile giriş yapabilirsin.")
        case .network: String(localized: "Bağlantı yok. İnternetini kontrol edip tekrar dene.")
        case .accountDisabled: String(localized: "Bu hesap kullanılamıyor. Destek ile iletişime geç.")
        case .other(let code): String(format: String(localized: "Google ile giriş şu anda tamamlanamadı. Tekrar dene. (%@)"), code)
        }
    }
}
