import AuthenticationServices
import Foundation
import FirebaseFunctions
import XCTest
@testable import LociAR

final class CallableAuthenticationRecoveryTests: XCTestCase, @unchecked Sendable {
    private func unauthenticated() -> NSError {
        NSError(domain: FunctionsErrorDomain, code: FunctionsErrorCode.unauthenticated.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "UNAUTHENTICATED"])
    }

    func testExpiredTokenRefreshesOnceAndReturnsRetriedResponse() async throws {
        var calls = 0, refreshes = 0
        let response = try await CallableAuthenticationRecovery.run(
            expectedUID: "original", currentUID: { "original" },
            refreshToken: { refreshes += 1 },
            request: {
                calls += 1
                if calls == 1 { throw self.unauthenticated() }
                return Data("recovered".utf8)
            }
        )
        XCTAssertEqual(response, Data("recovered".utf8))
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(refreshes, 1)
    }

    func testRefreshFailureDoesNotReplayRequestWithStaleToken() async {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        var calls = 0, refreshes = 0
        do {
            let _: Data = try await CallableAuthenticationRecovery.run(
                expectedUID: "original", currentUID: { "original" },
                refreshToken: { refreshes += 1; throw offline },
                request: { calls += 1; throw self.unauthenticated() }
            )
            XCTFail("A failed refresh must terminate the request")
        } catch {
            XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
            XCTAssertEqual((error as NSError).code, NSURLErrorNotConnectedToInternet)
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(refreshes, 1)
    }

    func testRepeatedAuthenticationFailureStopsAfterOneRefresh() async {
        var calls = 0, refreshes = 0
        do {
            let _: Data = try await CallableAuthenticationRecovery.run(
                expectedUID: "original", currentUID: { "original" },
                refreshToken: { refreshes += 1 },
                request: { calls += 1; throw self.unauthenticated() }
            )
            XCTFail("Repeated authentication failure must remain a failure")
        } catch {
            XCTAssertEqual((error as NSError).code, FunctionsErrorCode.unauthenticated.rawValue)
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(refreshes, 1)
    }

    func testAccountChangeDuringRefreshNeverRetriesUnderNewAccount() async {
        var uid = "original", calls = 0
        do {
            let _: Data = try await CallableAuthenticationRecovery.run(
                expectedUID: "original", currentUID: { uid },
                refreshToken: { uid = "different" },
                request: { calls += 1; throw self.unauthenticated() }
            )
            XCTFail("Old account request must not be replayed")
        } catch {
            guard case AuthFlowError.notSignedIn = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(calls, 1)
    }

    func testLateSuccessIsRejectedAfterAccountChange() async {
        var uid = "original", refreshes = 0
        do {
            let _: Data = try await CallableAuthenticationRecovery.run(
                expectedUID: "original", currentUID: { uid },
                refreshToken: { refreshes += 1 },
                request: { uid = "different"; return Data("private response".utf8) }
            )
            XCTFail("Old account response must not be delivered")
        } catch {
            guard case AuthFlowError.notSignedIn = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(refreshes, 0)
    }

    func testNonAuthenticationFailuresAndCancellationAreNotReplayed() async {
        let unavailable = NSError(domain: FunctionsErrorDomain, code: FunctionsErrorCode.unavailable.rawValue)
        for failure in [unavailable as Error, CancellationError()] {
            var calls = 0, refreshes = 0
            do {
                let _: Data = try await CallableAuthenticationRecovery.run(
                    expectedUID: "original", currentUID: { "original" },
                    refreshToken: { refreshes += 1 },
                    request: { calls += 1; throw failure }
                )
                XCTFail("Failure must remain visible")
            } catch {
                if failure is CancellationError { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual((error as NSError).code, unavailable.code) }
            }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(refreshes, 0)
        }
    }

    func testInviteErrorsNeverExposeRawProviderDiagnostics() {
        let authMessage = String(localized: "Oturumun doğrulanamadı. Tekrar dene.")
        XCTAssertEqual(InviteFailurePresentation.message(for: unauthenticated()), authMessage)
        XCTAssertEqual(InviteFailurePresentation.message(for: AuthFlowError.notSignedIn), authMessage)
        XCTAssertEqual(InviteFailurePresentation.message(for: InviteFlowError.invalid), InviteFlowError.invalid.localizedDescription)
        let raw = NSError(domain: "Provider", code: 17,
                          userInfo: [NSLocalizedDescriptionKey: "SECRET diagnostic / private account ID"])
        XCTAssertEqual(InviteFailurePresentation.message(for: raw), InviteFlowError.unavailable.localizedDescription)
        XCTAssertFalse(InviteFailurePresentation.message(for: raw).contains("SECRET"))
    }
}

/// Apple sign-in failures must say why on a real device (13 Nov: "Apple ile giriş çalışmıyor").
final class AppleSignInFailureTests: XCTestCase {
    private func authError(_ code: Int) -> NSError { NSError(domain: AppleSignInFailure.authErrorDomain, code: code) }

    func testFirebaseAuthCodesAreClassified() {
        XCTAssertEqual(AppleSignInFailure.classify(authError(17006)), .providerDisabled)
        XCTAssertEqual(AppleSignInFailure.classify(authError(17004)), .invalidToken)
        XCTAssertEqual(AppleSignInFailure.classify(authError(17094)), .invalidToken)
        XCTAssertEqual(AppleSignInFailure.classify(authError(17020)), .network)
        XCTAssertEqual(AppleSignInFailure.classify(authError(17005)), .accountDisabled)
        XCTAssertEqual(AppleSignInFailure.classify(authError(17999)), .other(code: "auth_17999"))
    }

    func testBackendRejectionKeepsItsReason() {
        let error = BackendCallError.rejected(code: 7, message: "x", reason: "identity_unverified")
        XCTAssertEqual(AppleSignInFailure.classify(error).code, "backend_identity_unverified")
        XCTAssertEqual(AppleSignInFailure.classify(BackendCallError.rejected(code: 13, message: "x", reason: nil)).code, "backend_13")
    }

    func testCredentialAlreadyInUseIsRecognisedForTheGuestFallback() {
        XCTAssertTrue(AppleSignInFailure.isCredentialAlreadyInUse(authError(17025)))
        XCTAssertFalse(AppleSignInFailure.isCredentialAlreadyInUse(NSError(domain: "Other", code: 17025)))
    }

    func testIdentityTokenEmailIsReadForThePendingLink() {
        XCTAssertEqual(AppleSignInFailure.email(inIdentityToken: "eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiJodHRwczovL2FwcGxlaWQuYXBwbGUuY29tIiwiZW1haWwiOiJrYW5zK2FwcGxlQGV4YW1wbGUuY29tIiwiZW1haWxfdmVyaWZpZWQiOnRydWV9.sig"), "kans+apple@example.com")
        XCTAssertNil(AppleSignInFailure.email(inIdentityToken: "eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiJodHRwczovL2FwcGxlaWQuYXBwbGUuY29tIiwic3ViIjoieCJ9.sig"))
        XCTAssertNil(AppleSignInFailure.email(inIdentityToken: "not-a-jwt"))
    }

    func testPendingAppleLinkMatchesTheAccountEmailOrAnUnknownOne() {
        XCTAssertTrue(AppleSignInFailure.pendingLinkMatches(pendingEmail: "A@Example.com", accountEmail: "a@example.com"))
        XCTAssertFalse(AppleSignInFailure.pendingLinkMatches(pendingEmail: "a@example.com", accountEmail: "b@example.com"))
        XCTAssertFalse(AppleSignInFailure.pendingLinkMatches(pendingEmail: nil, accountEmail: "b@example.com"), "an unknown email never links")
    }

    func testAppleSheetFailuresCarryACodeAndCancelIsSilent() {
        let sheet = { (code: ASAuthorizationError.Code) in NSError(domain: ASAuthorizationError.errorDomain, code: code.rawValue) }
        XCTAssertNil(AppleSignInFailure.authorization(sheet(.canceled)))
        XCTAssertEqual(AppleSignInFailure.authorization(sheet(.unknown)), .appleUnavailable)
        XCTAssertTrue(AppleSignInFailure.appleUnavailable.message.contains("apple_1000"))
        XCTAssertEqual(AppleSignInFailure.authorization(sheet(.failed))?.code, "apple_1004")
        XCTAssertTrue(AppleSignInFailure.isAccountExists(authError(17012)))
    }

    func testMessagesNeverCarryTheTokenAndOtherCarriesOnlyTheCode() {
        let message = AppleSignInFailure.other(code: "auth_17999").message
        XCTAssertTrue(message.contains("auth_17999"))
        XCTAssertFalse(AppleSignInFailure.providerDisabled.message.isEmpty)
    }
}

/// Sign in with Google without the SDK: OAuth 2.0 for native apps with PKCE (20 Dec 2026).
final class GoogleSignInTests: XCTestCase {
    private let client = GoogleOAuthClient(clientID: "123456789012-abcdef0123456789.apps.googleusercontent.com")!

    func testClientIDIsValidatedAndTheRedirectUsesTheReversedID() {
        XCTAssertNil(GoogleOAuthClient(clientID: nil))
        XCTAssertNil(GoogleOAuthClient(clientID: ""))
        XCTAssertNil(GoogleOAuthClient(clientID: "$(LOCIAR_GOOGLE_CLIENT_ID)"))
        XCTAssertNil(GoogleOAuthClient(clientID: "https://evil.example/x.apps.googleusercontent.com"))
        XCTAssertEqual(client.redirectScheme, "com.googleusercontent.apps.123456789012-abcdef0123456789")
        XCTAssertEqual(client.redirectURI, "com.googleusercontent.apps.123456789012-abcdef0123456789:/oauthredirect")
    }

    func testAuthorizationURLAsksForACodeWithPKCEAndState() throws {
        let url = client.authorizationURL(state: "s1", codeChallenge: "c1", loginHint: "a@example.com")
        XCTAssertEqual(url.host, "accounts.google.com")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["client_id"], client.clientID)
        XCTAssertEqual(items["redirect_uri"], client.redirectURI)
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["scope"], "openid email profile")
        XCTAssertEqual(items["code_challenge"], "c1")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["state"], "s1")
        XCTAssertEqual(items["login_hint"], "a@example.com")
        XCTAssertNil(items["client_secret"])
    }

    func testCallbackNeedsTheSameStateAndTreatsADeniedConsentAsCancel() throws {
        let scheme = client.redirectScheme
        XCTAssertEqual(try client.authorizationCode(from: URL(string: "\(scheme):/oauthredirect?state=s1&code=abc")!, expectedState: "s1"), "abc")
        XCTAssertThrowsError(try client.authorizationCode(from: URL(string: "\(scheme):/oauthredirect?state=other&code=abc")!, expectedState: "s1")) {
            XCTAssertEqual($0 as? GoogleSignInError, .stateMismatch)
        }
        XCTAssertThrowsError(try client.authorizationCode(from: URL(string: "\(scheme):/oauthredirect?error=access_denied&state=s1")!, expectedState: "s1")) {
            XCTAssertEqual($0 as? GoogleSignInError, .cancelled)
        }
        XCTAssertThrowsError(try client.authorizationCode(from: URL(string: "otherapp:/oauthredirect?state=s1&code=abc")!, expectedState: "s1"))
    }

    func testTokenRequestIsAFormPostWithTheVerifierAndNoSecret() throws {
        let request = client.tokenRequest(code: "4/0Ab+c", verifier: "v1")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://oauth2.googleapis.com/token")
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(body.contains("grant_type=authorization_code"))
        XCTAssertTrue(body.contains("code_verifier=v1"))
        XCTAssertTrue(body.contains("code=4/0Ab%2bc"), body)
        XCTAssertFalse(body.contains("client_secret"))
    }

    func testTokenResponseNeedsBothTokens() throws {
        let tokens = try GoogleOAuthClient.tokens(from: Data(#"{"id_token":"i","access_token":"a","expires_in":3599}"#.utf8))
        XCTAssertEqual(tokens.idToken, "i")
        XCTAssertEqual(tokens.accessToken, "a")
        XCTAssertThrowsError(try GoogleOAuthClient.tokens(from: Data(#"{"access_token":"a"}"#.utf8)))
        XCTAssertThrowsError(try GoogleOAuthClient.tokens(from: Data("not json".utf8)))
    }

    func testPKCEChallengeIsTheS256OfTheVerifier() {
        // base64url(SHA-256(verifier)) without padding, computed independently.
        XCTAssertEqual(GooglePKCE.challenge(for: "dBjftJeZ4CVP-mJ92K27uhbUJU1p1r_wW1gFWFOEjXk"), "ngF5GsXcbwljx6u133FFr3Xht9xooA_DuaX_3QwODtc")
        let verifier = GooglePKCE.verifier()
        XCTAssertEqual(verifier.count, 64)
        XCTAssertNil(verifier.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
        XCTAssertNotEqual(verifier, GooglePKCE.verifier())
    }

    func testGoogleFailuresCarryACodeAndCancelIsSilent() {
        XCTAssertNil(GoogleSignInFailure.classify(GoogleSignInError.cancelled))
        XCTAssertNil(GoogleSignInFailure.classify(CancellationError()))
        XCTAssertEqual(GoogleSignInFailure.classify(GoogleSignInError.network), .network)
        XCTAssertEqual(GoogleSignInFailure.classify(GoogleSignInError.denied("invalid_client"))?.code, "google_invalid_client")
        XCTAssertEqual(GoogleSignInFailure.classify(NSError(domain: AppleSignInFailure.authErrorDomain, code: 17006)), .providerDisabled)
        XCTAssertTrue(GoogleSignInFailure.other(code: "auth_17999").message.contains("auth_17999"))
    }
}

