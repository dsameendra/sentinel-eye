// Targeted M100 mutation-kill tests for U-27 (non-equivalent surviving mutants:
// M09, M10, M12, M14, M27, M28, M29, M30, M33, M38, M40, M41).
// Does not modify frozen SessionTests.swift or production sources.

import Foundation
import Testing
@testable import SentinelCore

private actor MutationFakeKeychain: KeychainStoring {
    var items: [String: String] = [:]
    var readError: KeychainError?
    var deleteCalls: [(service: String, account: String)] = []

    private func key(service: String, account: String) -> String {
        "\(service)::\(account)"
    }

    func seed(
        value: String,
        service: String = SessionConstants.keychainService,
        account: String = SessionConstants.keychainAccount
    ) {
        items[key(service: service, account: account)] = value
    }

    func setReadError(_ error: KeychainError?) {
        readError = error
    }

    func read(service: String, account: String) async throws -> String? {
        if let readError {
            throw readError
        }
        return items[key(service: service, account: account)]
    }

    func write(_ value: String, service: String, account: String) async throws {
        items[key(service: service, account: account)] = value
    }

    func delete(service: String, account: String) async throws {
        deleteCalls.append((service, account))
        items.removeValue(forKey: key(service: service, account: account))
    }
}

private actor MutationEventLog {
    var events: [String] = []
    func record(_ event: String) { events.append(event) }
}

private actor ReentrancyCapture {
    var isSignedInDuringClose: Bool?
    var nestedResult: Bool?

    func record(isSignedIn: Bool, nested: Bool) {
        isSignedInDuringClose = isSignedIn
        nestedResult = nested
    }
}

@Suite("U-27 M100 mutation-kill tests")
struct SessionMutationTests {
    @Test("M09: SetCookieParser requires exact cookie name and rejects substring matches")
    func m09ExactCookieName() {
        #expect(SetCookieParser.extractSessionToken(from: ["Set-Cookie": "my_se_session=evil; Path=/"]) == nil)
        #expect(SetCookieParser.extractSessionToken(from: ["Set-Cookie": "se_session_extra=evil; Path=/"]) == nil)
        #expect(SetCookieParser.extractSessionToken(fromSetCookieLines: [
            "my_se_session=evil; Path=/",
            "se_session_extra=evil; Path=/",
        ]) == nil)
    }

    @Test("M10: SetCookieParser uses last-wins when multiple se_session lines are present")
    func m10LastCookieWins() {
        let fromLines = SetCookieParser.extractSessionToken(fromSetCookieLines: [
            "se_session=first_tok; Path=/; HttpOnly",
            "se_session=second_tok; Path=/; HttpOnly",
        ])
        #expect(fromLines?.rawValue == "second_tok")

        let fromHeader = SetCookieParser.extractSessionToken(from: [
            "Set-Cookie": "se_session=first_tok; Path=/\nse_session=second_tok; Path=/",
        ])
        #expect(fromHeader?.rawValue == "second_tok")
    }

    @Test("M12: LoginRequestBody.init(from:) forces remember to true even when JSON has false")
    func m12DecodeForcesRememberTrue() throws {
        let json = Data(#"{"username":"admin","password":"secret","remember":false}"#.utf8)
        let decoded = try JSONDecoder().decode(LoginRequestBody.self, from: json)
        #expect(decoded.username == "admin")
        #expect(decoded.password == "secret")
        #expect(decoded.remember == true)
    }

    @Test("M14: LoginRequestBody.customMirror redacts password and omits plaintext")
    func m14CustomMirrorRedactsPassword() {
        let password = "ultra-secret-password-m14"
        let body = LoginRequestBody(username: "admin", password: password)
        let mirror = Mirror(reflecting: body)
        let children = Dictionary(uniqueKeysWithValues: mirror.children.compactMap { child in
            child.label.map { ($0, String(describing: child.value)) }
        })
        #expect(children["password"] == "<redacted>")
        #expect(children["username"] == "admin")
        let allValues = children.values.joined(separator: " ")
        #expect(!allValues.contains(password))
    }

    @Test("M27: handleInvalidation preserves existing previousSavedRoute over currentRoute")
    func m27PreservesPreviousSavedRoute() {
        let action = SessionDecision.handleInvalidation(
            currentlySignedIn: true,
            currentRoute: "live",
            previousSavedRoute: "events"
        )
        #expect(action.savedRoute == "events")
        #expect(action.closeAllSockets == true)
        #expect(action.deleteStoredSession == true)
        #expect(action.transitionToSignIn == true)
    }

    @Test("M28: sanitizeSavedRoute rejects protocol-relative // routes")
    func m28RejectsProtocolRelativeRoute() {
        let action = SessionDecision.handleInvalidation(
            currentlySignedIn: true,
            currentRoute: "//evil.example/path",
            previousSavedRoute: nil
        )
        #expect(action.savedRoute == nil)
    }

    @Test("M29: sanitizeSavedRoute rejects signin and logout auth routes")
    func m29RejectsAuthRoutes() {
        for route in ["/signin", "signin", "/logout", "logout"] {
            let action = SessionDecision.handleInvalidation(
                currentlySignedIn: true,
                currentRoute: route,
                previousSavedRoute: nil
            )
            #expect(action.savedRoute == nil, "expected nil for auth route \(route)")
        }
    }

    @Test("M30: sanitizeSavedRoute rejects scheme-bearing routes containing colon")
    func m30RejectsSchemeRoutes() {
        for route in ["https://evil.example", "javascript:alert(1)"] {
            let action = SessionDecision.handleInvalidation(
                currentlySignedIn: true,
                currentRoute: route,
                previousSavedRoute: nil
            )
            #expect(action.savedRoute == nil, "expected nil for scheme route \(route)")
        }
    }

    @Test("M33: isValidTwoFactorCode rejects recovery code with wrong separator at index 4")
    func m33RecoveryCodeRequiresHyphen() {
        #expect(SessionDecision.isValidTwoFactorCode("abcdXefgh", recovery: true) == false)
        #expect(SessionDecision.isValidTwoFactorCode("abcd-efgh", recovery: true) == true)
    }

    @Test("M38: loadStoredSession treats itemNotFound as clean signed-out without deleting")
    func m38ItemNotFoundDoesNotDelete() async {
        let keychain = MutationFakeKeychain()
        await keychain.setReadError(.itemNotFound)
        let store = SessionStoreCore(keychain: keychain)

        let result = await store.loadStoredSession()
        #expect(result.token == nil)
        #expect(result.error == nil)
        #expect(await store.isSignedIn == false)
        #expect(await keychain.deleteCalls.count == 0)
    }

    @Test("M40: handleUnauthorized clears token before awaiting closeAllSockets for actor re-entrancy")
    func m40ReentrancySeesSignedOut() async {
        let keychain = MutationFakeKeychain()
        let store = SessionStoreCore(keychain: keychain)
        let token = SessionToken(rawValue: "tok_reentrant_m40")!
        _ = await store.saveSession(token)

        let log = MutationEventLog()
        let capture = ReentrancyCapture()
        let first = await store.handleUnauthorized(currentRoute: "events") {
            await log.record("outer-close")
            let signedInNow = await store.isSignedIn
            let nested = await store.handleUnauthorized(currentRoute: "live") {
                await log.record("nested-close")
            }
            await capture.record(isSignedIn: signedInNow, nested: nested)
        }

        #expect(first == true)
        #expect(await capture.isSignedInDuringClose == false)
        #expect(await capture.nestedResult == false)
        #expect(await log.events == ["outer-close"])
        #expect(await store.consumeSavedRoute() == "events")
    }

    @Test("M41: readWithTimeout clamps non-finite and negative timeouts without trapping")
    func m41NonFiniteAndNegativeTimeoutClamp() async {
        let keychain = MutationFakeKeychain()
        await keychain.seed(value: "tok_fast_m41")

        let infinitePolicy = KeychainPolicy(readTimeoutSeconds: .infinity)
        let infiniteStore = SessionStoreCore(keychain: keychain, policy: infinitePolicy)
        let infiniteResult = await infiniteStore.loadStoredSession()
        #expect(infiniteResult.token?.rawValue == "tok_fast_m41")
        #expect(infiniteResult.error == nil)

        let negativePolicy = KeychainPolicy(readTimeoutSeconds: -5)
        let negativeStore = SessionStoreCore(keychain: keychain, policy: negativePolicy)
        let negativeResult = await negativeStore.loadStoredSession()
        #expect(negativeResult.error == nil || negativeResult.error == .timedOut)
    }
}
