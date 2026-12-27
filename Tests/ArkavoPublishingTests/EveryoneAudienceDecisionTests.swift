import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// What the platform is asked before new content is for everyone on Arkavo, and what each answer does: the exact request
/// and the answers that count, what is kept, who is offered the choice, and that a stored choice the platform doesn't
/// permit stops every listing before a prompt, a seal or an upload, while taking content down asks nothing. The
/// transport is injected and no request leaves the process.
@MainActor
final class EveryoneAudienceDecisionTests: XCTestCase {
    private nonisolated static let sub = TestTokens.sub
    private nonisolated static let other = TestTokens.owner
    /// 2026-10-19T01:02:03Z.
    private nonisolated static let now = Date(timeIntervalSince1970: 1_792_371_723)
    private nonisolated static let token = TestTokens.token(sub: TestTokens.sub, exp: 1_792_371_723 + 3600)
    private nonisolated static let platformURL = URL(string: TrustedKAS.test.platformURL)!
    private var sub: String { Self.sub }
    private var officialFQN: String { "https://arkavo.net/attr/official/value/\(sub)" }
    private let campaignFQN = CatalogFixtures.campaignFQN

    private let permit = #"{"decision":{"ephemeralResourceId":"resource-0","decision":"DECISION_PERMIT"}}"#
    private let deny = #"{"decision":{"decision":"DECISION_DENY","denyReason":"denied"}}"#

    // MARK: - Doubles

    /// The platform: answers from `script`, whose last answer repeats, and keeps what it was sent.
    private final class Platform: @unchecked Sendable {
        enum Answer {
            case status(Int, String)
            case failure(any Error)
        }

        private let lock = NSLock()
        private var script: [Answer]
        private var sent: [URLRequest] = []

        init(_ script: Answer...) { self.script = script }

        var requests: [URLRequest] { lock.withLock { sent } }

        func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            let answer = lock.withLock {
                sent.append(request)
                return script.count > 1 ? script.removeFirst() : script[0]
            }
            switch answer {
            case .status(let status, let body):
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/2",
                                               headerFields: ["Content-Type": "application/json"])!
                return (Data(body.utf8), response)
            case .failure(let error):
                throw error
            }
        }
    }

    /// The platform's answers as the permission gets them: the one a test sets, and whom it was asked about.
    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var current: EveryoneAudienceAnswer
        private var subs: [String] = []

        init(_ answer: EveryoneAudienceAnswer) { current = answer }

        var next: EveryoneAudienceAnswer {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }

        var asked: [String] { lock.withLock { subs } }

        func answer(_ sub: String) -> EveryoneAudienceAnswer {
            lock.withLock {
                subs.append(sub)
                return current
            }
        }
    }

    private func decision(_ platform: Platform, token: String? = EveryoneAudienceDecisionTests.token) -> EveryoneAudienceDecision {
        EveryoneAudienceDecision(platformURL: Self.platformURL, transport: PublishingTransport { try platform.send($0) },
                                 token: { token }, now: { Self.now })
    }

    private func choice(_ answers: Answers, stored: Bool, defaults: UserDefaults? = nil) -> CatalogAudienceChoice {
        let choice = CatalogAudienceChoice(storage: .userDefaults(defaults ?? ThrowawayDefaults.make(for: self)), key: TestKeys.everyone,
                                           permission: EveryoneAudiencePermission { answers.answer($0) }, isEnabled: true)
        if stored { choice.setChosen(true, sub: sub) }
        return choice
    }

    /// The refusal `isEveryone(sub:)` throws, or nil with what it answered.
    private func refusal(of choice: CatalogAudienceChoice, sub: String) async -> (EveryoneAudienceRefusal?, Bool?) {
        do throws(EveryoneAudienceRefusal) {
            return (nil, try await choice.isEveryone(sub: sub))
        } catch {
            return (error, nil)
        }
    }

    // MARK: - The request and the answers

    func testTheRequestIsTheOneShapeThePlatformTakes() async throws {
        let platform = Platform(.status(200, permit))
        let answer = await decision(platform).answer(for: sub)
        XCTAssertEqual(answer, .permitted)

        XCTAssertEqual(platform.requests.count, 1)
        let request = try XCTUnwrap(platform.requests.first)
        XCTAssertEqual(request.url?.absoluteString,
                       "https://platform.arkavo.net/authorization.v2.AuthorizationService/GetDecision")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.allHTTPHeaderFields,
                       ["Content-Type": "application/json", "Authorization": "Bearer \(Self.token)"])
        XCTAssertEqual(
            String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self),
            #"{"action":{"name":"publish"},"entityIdentifier":{"withRequestToken":true},"resource":{"attributeValues":{"fqns":["\#(officialFQN)"]}}}"#)
        XCTAssertEqual(request.timeoutInterval, 10)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertFalse(request.httpShouldHandleCookies)

        // The session it is meant to go out on: the KAS client's.
        let session = OpenTDFCatalogKASClient.makeSession()
        XCTAssertEqual(session.configuration.tlsMinimumSupportedProtocolVersion, .TLSv13)
        XCTAssertFalse(session.configuration.httpShouldSetCookies)
        XCTAssertNotNil(session.delegate, "refuses redirects")
        session.invalidateAndCancel()
    }

    func testOnlyAnExactDecisionInA200IsAnAnswer() async {
        let cases: [(String, Platform.Answer, EveryoneAudienceAnswer)] = [
            ("a permit", .status(200, permit), .permitted),
            ("a denial", .status(200, deny), .denied),
            ("no decision made", .status(200, #"{"decision":{"decision":"DECISION_UNSPECIFIED"}}"#), .noAnswer),
            ("another spelling", .status(200, #"{"decision":{"decision":"decision_permit"}}"#), .noAnswer),
            ("a number", .status(200, #"{"decision":{"decision":2}}"#), .noAnswer),
            ("no decision", .status(200, #"{"decision":{}}"#), .noAnswer),
            ("the decision one level up", .status(200, #"{"decision":"DECISION_PERMIT"}"#), .noAnswer),
            ("an empty object", .status(200, "{}"), .noAnswer),
            ("no JSON", .status(200, "DECISION_PERMIT"), .noAnswer),
            ("an empty body", .status(200, ""), .noAnswer),
            ("a refused request", .status(400, #"{"code":"invalid_argument"}"#), .noAnswer),
            ("a permit under another status", .status(201, permit), .noAnswer),
            ("a denial under another status", .status(403, deny), .noAnswer),
            ("a redirect", .status(307, ""), .noAnswer),
            ("a refused token", .status(401, #"{"code":"unauthenticated"}"#), .noAnswer),
            ("no such route", .status(404, #"{"code":"unimplemented"}"#), .noAnswer),
            ("an unavailable service", .status(503, ""), .noAnswer),
            ("a device that is offline", .failure(URLError(.notConnectedToInternet)), .noAnswer),
            ("a timeout", .failure(URLError(.timedOut)), .noAnswer),
        ]
        for (label, answer, expected) in cases {
            let platform = Platform(answer)
            let actual = await decision(platform).answer(for: sub)
            XCTAssertEqual(actual, expected, label)
            XCTAssertEqual(platform.requests.count, 1, "\(label): asked once, with no retry of its own")
        }
    }

    func testNothingIsSentWithoutAnUnexpiredTokenOfTheAskedAccount() async {
        let expiry = UInt32(Self.now.timeIntervalSince1970)
        let cases: [(String, String?, String)] = [
            ("signed out", nil, sub),
            ("another account's token", TestTokens.token(sub: Self.other, exp: expiry + 3600), sub),
            ("a token for the id in another spelling", TestTokens.token(sub: sub.uppercased(), exp: expiry + 3600), sub),
            ("an expired token", TestTokens.token(sub: sub, exp: expiry), sub),
            ("a token with no expiry", TestTokens.token(sub: sub), sub),
            ("an unreadable token", "token", sub),
            ("an id that can have no official attribute",
             TestTokens.token(sub: sub.uppercased(), exp: expiry + 3600), sub.uppercased()),
        ]
        for (label, token, asked) in cases {
            let platform = Platform(.status(200, permit))
            let answer = await decision(platform, token: token).answer(for: asked)
            XCTAssertEqual(answer, .noAnswer, label)
            XCTAssertEqual(platform.requests.count, 0, label)
        }
    }

    // MARK: - What is kept

    func testAPermitAndADenialAreKeptAndNoAnswerIsAskedAgain() async {
        let answers = Answers(.noAnswer)
        let permission = EveryoneAudiencePermission { answers.answer($0) }
        func ask(_ sub: String = EveryoneAudienceDecisionTests.sub, keepsDenial: Bool = true) async -> EveryoneAudienceAnswer {
            await permission.answer(sub: sub, keepsDenial: keepsDenial)
        }
        var answer = await ask()
        XCTAssertEqual(answer, .noAnswer)
        answer = await ask()
        XCTAssertEqual(answer, .noAnswer)
        XCTAssertEqual(answers.asked.count, 2, "no answer is never kept")

        answers.next = .denied
        answer = await ask()
        XCTAssertEqual(answer, .denied)
        answers.next = .permitted
        answer = await ask()
        XCTAssertEqual(answer, .denied, "a denial is kept for an account with no stored choice")
        XCTAssertEqual(answers.asked.count, 3)

        // With a stored choice a denial is asked about again, and is not kept for later either.
        answers.next = .denied
        answer = await ask(keepsDenial: false)
        XCTAssertEqual(answer, .denied)
        answer = await ask(keepsDenial: false)
        XCTAssertEqual(answer, .denied)
        XCTAssertEqual(answers.asked.count, 5)
        answers.next = .permitted
        answer = await ask()
        XCTAssertEqual(answer, .permitted)
        XCTAssertEqual(answers.asked.count, 6)

        // A permit is kept either way, for that account alone.
        answers.next = .denied
        for keepsDenial in [true, false] {
            answer = await ask(keepsDenial: keepsDenial)
            XCTAssertEqual(answer, .permitted)
        }
        XCTAssertEqual(answers.asked.count, 6)
        answer = await ask(Self.other)
        XCTAssertEqual(answer, .denied)
        XCTAssertEqual(answers.asked.last, Self.other)

        // The node refused: the permit is dropped, the other account's answer is not.
        await permission.forget(sub: sub)
        answer = await ask()
        XCTAssertEqual(answer, .denied)
        XCTAssertEqual(answers.asked.count, 8)
        _ = await ask(Self.other)
        XCTAssertEqual(answers.asked.count, 8)
    }

    /// The stored session token, as a test replaces it.
    private final class Session: @unchecked Sendable {
        private let lock = NSLock()
        private var current: String?

        init(_ token: String?) { current = token }

        var token: String? {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }
    }

    /// The platform reads the person from the token, so a denial speaks for that token alone: the next token is asked
    /// about, and the choice is offered when it is permitted.
    func testADenialIsKeptOnlyForTheTokenItWasGivenFor() async {
        let answers = Answers(.denied)
        let session = Session("the first token")
        let permission = EveryoneAudiencePermission(session: { session.token }, ask: { answers.answer($0) })
        let choice = CatalogAudienceChoice(storage: .userDefaults(ThrowawayDefaults.make(for: self)), key: TestKeys.everyone,
                                           permission: permission, isEnabled: true)
        for _ in 0 ..< 2 {
            let offered = await choice.isOffered(sub: sub)
            XCTAssertFalse(offered)
        }
        XCTAssertEqual(answers.asked.count, 1, "kept while the token is the same")

        session.token = "the next token"
        answers.next = .permitted
        var offered = await choice.isOffered(sub: sub)
        XCTAssertTrue(offered)
        XCTAssertEqual(answers.asked.count, 2)

        // A permit outlives the token: the node decides again when the catalog is saved.
        session.token = "renewed"
        answers.next = .denied
        offered = await choice.isOffered(sub: sub)
        XCTAssertTrue(offered)
        XCTAssertEqual(answers.asked.count, 2)
    }

    func testAQuestionAskedWithTheEarlierTokenIsNotSharedWithTheNextOne() async {
        let answers = Answers(.denied)
        let session = Session("the first token")
        let gate = Gate()
        let permission = EveryoneAudiencePermission(session: { session.token }, ask: { sub in
            let answer = answers.answer(sub)
            if answer == .denied { await gate.pass() }
            return answer
        })
        let early = Task { await permission.answer(sub: Self.sub, keepsDenial: true) }
        await gate.untilStarted()
        session.token = "the next token"
        answers.next = .permitted
        let later = Task { await permission.answer(sub: Self.sub, keepsDenial: true) }
        // Long enough for the later one to be asked, or to join the earlier one, which only the gate ends.
        for _ in 0 ..< 200 { await Task.yield() }
        await gate.open()
        let second = await later.value
        XCTAssertEqual(second, .permitted)
        let first = await early.value
        XCTAssertEqual(first, .denied)
        let kept = await permission.answer(sub: sub, keepsDenial: true)
        XCTAssertEqual(kept, .permitted, "the earlier token's denial doesn't replace the later permit")
        XCTAssertEqual(answers.asked.count, 2)
    }

    /// A denial can be temporary, and the creator asked to look again.
    func testLookingAgainAsksAfterADenialAndKeepsAPermit() async {
        let answers = Answers(.denied)
        let choice = choice(answers, stored: false)
        var offered = await choice.isOffered(sub: sub)
        XCTAssertFalse(offered)
        answers.next = .permitted
        offered = await choice.isOffered(sub: sub)
        XCTAssertFalse(offered, "the kept denial")
        await choice.askAgain(sub: sub)
        offered = await choice.isOffered(sub: sub)
        XCTAssertTrue(offered)
        XCTAssertEqual(answers.asked.count, 2)

        answers.next = .noAnswer
        await choice.askAgain(sub: sub)
        await choice.askAgain(sub: nil)
        offered = await choice.isOffered(sub: sub)
        XCTAssertTrue(offered, "a permit is kept: no answer now must not take the offer away")
        XCTAssertEqual(answers.asked.count, 2)
    }

    /// Holds the first question until the test lets it go.
    private actor Gate {
        private var started = false
        private var isOpen = false
        private var waitingForStart: [CheckedContinuation<Void, Never>] = []
        private var waitingForOpen: [CheckedContinuation<Void, Never>] = []

        func pass() async {
            started = true
            waitingForStart.forEach { $0.resume() }
            waitingForStart = []
            if !isOpen { await withCheckedContinuation { waitingForOpen.append($0) } }
        }

        func untilStarted() async {
            if !started { await withCheckedContinuation { waitingForStart.append($0) } }
        }

        func open() {
            isOpen = true
            waitingForOpen.forEach { $0.resume() }
            waitingForOpen = []
        }
    }

    func testCallersAtTheSameTimeShareOneRequest() async {
        let platform = Platform(.status(200, permit))
        let gate = Gate()
        let decision = EveryoneAudienceDecision(
            platformURL: Self.platformURL,
            transport: PublishingTransport { request in
                let answer = try platform.send(request)
                await gate.pass()
                return answer
            }, token: { Self.token }, now: { Self.now })
        let permission = EveryoneAudiencePermission { await decision.answer(for: $0) }
        let callers = (0 ..< 20).map { index in
            Task { await permission.answer(sub: Self.sub, keepsDenial: index.isMultiple(of: 2)) }
        }
        await gate.untilStarted()
        await gate.open()
        for caller in callers {
            let answer = await caller.value
            XCTAssertEqual(answer, .permitted)
        }
        XCTAssertEqual(platform.requests.count, 1)
    }

    func testAnAnswerOnItsWayWhenTheNodeRefusesIsNotKept() async {
        let answers = Answers(.permitted)
        let gate = Gate()
        let permission = EveryoneAudiencePermission { sub in
            let answer = answers.answer(sub)
            await gate.pass()
            return answer
        }
        let caller = Task { await permission.answer(sub: Self.sub, keepsDenial: false) }
        await gate.untilStarted()
        await permission.forget(sub: sub)
        await gate.open()
        let early = await caller.value
        XCTAssertEqual(early, .permitted, "the caller that asked still gets its answer")
        answers.next = .denied
        let later = await permission.answer(sub: sub, keepsDenial: false)
        XCTAssertEqual(later, .denied, "the next question is asked anew")
        XCTAssertEqual(answers.asked.count, 2)
    }

    // MARK: - Who is offered the choice

    func testWithoutAStoredChoiceTheOfferNeedsAPermit() async {
        for (answer, expected) in [(EveryoneAudienceAnswer.permitted, true), (.denied, false), (.noAnswer, false)] {
            let answers = Answers(answer)
            let offered = await choice(answers, stored: false).isOffered(sub: sub)
            XCTAssertEqual(offered, expected, "\(answer)")
            XCTAssertEqual(answers.asked, [sub], "\(answer)")
        }
        // Signed out, and for an id that can have no official attribute, nothing is asked.
        let answers = Answers(.permitted)
        for account in [nil, sub.uppercased(), "arkavo:\(sub)"] as [String?] {
            let offered = await choice(answers, stored: false).isOffered(sub: account)
            XCTAssertFalse(offered, account ?? "signed out")
        }
        XCTAssertEqual(answers.asked, [])
    }

    func testTheOfferStaysWhileAChoiceIsStoredSoItCanBeTurnedOff() async throws {
        for answer in [EveryoneAudienceAnswer.permitted, .denied, .noAnswer] {
            let answers = Answers(answer)
            let choice = choice(answers, stored: true)
            let offered = await choice.isOffered(sub: sub)
            XCTAssertTrue(offered, "\(answer)")
            XCTAssertEqual(answers.asked, [], "\(answer): offered without asking")

            // Turned off, the audience is the usual one, with nothing asked for it.
            choice.setChosen(false, sub: sub)
            let everyone = try await choice.isEveryone(sub: sub)
            XCTAssertFalse(everyone, "\(answer)")
            XCTAssertEqual(answers.asked, [], "\(answer)")
            // And the offer is back to needing a permit.
            let offeredAfter = await choice.isOffered(sub: sub)
            XCTAssertEqual(offeredAfter, answer == .permitted, "\(answer)")
        }
    }

    // MARK: - A stored choice

    func testAStoredChoiceIsFollowedOrRefusedNeverReplaced() async {
        let answers = Answers(.noAnswer)
        let choice = choice(answers, stored: true)
        var (refused, everyone) = await refusal(of: choice, sub: sub)
        XCTAssertEqual(refused, .unanswered)
        answers.next = .denied
        for _ in 0 ..< 2 {
            (refused, everyone) = await refusal(of: choice, sub: sub)
            XCTAssertEqual(refused, .notPermitted)
        }
        XCTAssertEqual(answers.asked.count, 3, "a denial can be temporary: it is asked about each time")
        answers.next = .permitted
        (refused, everyone) = await refusal(of: choice, sub: sub)
        XCTAssertNil(refused)
        XCTAssertEqual(everyone, true)
        answers.next = .denied
        (refused, everyone) = await refusal(of: choice, sub: sub)
        XCTAssertEqual(everyone, true, "a permit is kept for the session")
        XCTAssertEqual(answers.asked.count, 4)
        XCTAssertTrue(choice.isChosen(sub: sub), "the choice itself is the creator's to change")

        // An id that can have no official attribute can't be asked about: refused, never given another audience.
        choice.setChosen(true, sub: sub.uppercased())
        (refused, everyone) = await refusal(of: choice, sub: sub.uppercased())
        XCTAssertEqual(refused, .unanswered)
        XCTAssertEqual(answers.asked.count, 4)
        // Another account on this device, with no choice of its own, is not held to this one's.
        (refused, everyone) = await refusal(of: choice, sub: Self.other)
        XCTAssertNil(refused)
        XCTAssertEqual(everyone, false)
        XCTAssertEqual(answers.asked.count, 4)
    }

    func testEachRefusalOfAListingIsItsOwnPublishError() {
        let errors: [(CatalogTagError, IrohPublishError, String)] = [
            (.everyoneUnchecked, .everyoneUnchecked, "everyoneUnchecked"),
            (.everyoneNotPermitted, .everyoneNotPermitted, "everyoneNotPermitted"),
        ]
        for (refusal, expected, line) in errors {
            XCTAssertEqual(IrohPublishError(catalogError: refusal), expected)
            XCTAssertEqual("\(refusal)", line)
            XCTAssertEqual("\(expected)", line)
            XCTAssertFalse(expected.asksForUpload, "nothing a push of the archive repairs")
        }
    }

    // MARK: - The catalog

    private struct Harness {
        let service: CatalogTagService
        let stub: CatalogStub
        let sealer: TestCatalogSealer
        let credentials: Credentials
        let passkey: Prompts
        let choice: CatalogAudienceChoice
    }

    private final class Prompts: @unchecked Sendable {
        private let lock = NSLock()
        private var prompts = 0

        var count: Int { lock.withLock { prompts } }
        func note() { lock.withLock { prompts += 1 } }
    }

    /// A catalog service wired over `choice` as an app wires it, for an account whose token names a campaign and whose
    /// kept manifests are `kept`.
    private func harness(_ answers: Answers, stored: Bool = true, kept: Data) throws -> Harness {
        let choice = choice(answers, stored: stored)
        let manifests = CatalogFixtures.manifestStore(for: self)
        for hash in [CatalogFixtures.hashA, CatalogFixtures.hashB] { try manifests.store(kept, for: hash) }
        let stub = CatalogStub(sub: sub)
        let sealer = TestCatalogSealer()
        let credentials = Credentials(token: Self.token, sub: sub)
        let prompts = Prompts()
        let service = Self.makeService(stub: stub, defaults: ThrowawayDefaults.make(for: self), credentials: credentials,
                                       sealer: sealer, manifests: manifests, prompts: prompts, choice: choice)
        return Harness(service: service, stub: stub, sealer: sealer, credentials: credentials, passkey: prompts, choice: choice)
    }

    /// Built outside the main actor, so the injected closures are not tied to the test's isolation.
    private nonisolated static func makeService(
        stub: CatalogStub, defaults: UserDefaults, credentials: Credentials, sealer: TestCatalogSealer,
        manifests: CatalogManifestDirectory, prompts: Prompts, choice: CatalogAudienceChoice
    ) -> CatalogTagService {
        CatalogTagService.test(
            stub: stub,
            assertion: { challenge, allowed in
                prompts.note()
                return try await CatalogFixtures.signingPasskey(challenge, allowed)
            },
            storage: .userDefaults(defaults), tokenProvider: { credentials.token }, subProvider: { credentials.sub },
            campaignProvider: { credentials.campaign },
            everyoneProvider: { try await choice.isEveryone(sub: $0) },
            everyoneRefused: { await choice.permission.forget(sub: $0) },
            everyoneAudience: true, sealer: sealer, manifests: manifests, now: { now })
    }

    private var officialManifest: Data { CatalogFixtures.recordingManifest(attributes: [officialFQN]) }

    private func expect(_ expected: CatalogTagError, _ context: String = "", line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("\(context): expected \(expected)", line: line)
        } catch {
            XCTAssertEqual(error as? CatalogTagError, expected, context, line: line)
        }
    }

    func testAListingIsNeverSealedForAnotherAudienceThanTheOneChosen() async throws {
        let refusals: [(EveryoneAudienceAnswer, CatalogTagError)] = [(.noAnswer, .everyoneUnchecked), (.denied, .everyoneNotPermitted)]
        for (answer, expected) in refusals {
            let answers = Answers(answer)
            let h = try harness(answers, kept: CatalogFixtures.recordingManifest)
            // A recording protected for the campaign the token names would fit the campaign's catalog, which is not
            // what the creator chose; one protected for everyone is what they chose, and may not be listed now.
            for manifest in [CatalogFixtures.recordingManifest, officialManifest] {
                let publication = CatalogFixtures.publication("rec-a", hash: CatalogFixtures.hashA, title: "Take", manifest: manifest)
                await expect(expected, "\(answer)") { try await h.service.upsert(publication) }
                await expect(expected, "\(answer)") { _ = try await h.service.prepare(.list(publication), beforeSigning: { _ in }) }
            }
            await expect(expected, "\(answer)") { _ = try await h.service.audience() }
            let requests = await h.stub.requests.count
            XCTAssertEqual(requests, 0, "\(answer): nothing is even read")
            XCTAssertEqual(h.sealer.envelopeSeals.count, 0, "\(answer)")
            XCTAssertEqual(h.passkey.count, 0, "\(answer)")
            XCTAssertEqual(answers.asked.count, 5, "\(answer): asked each time it is needed")

            // Once the platform permits it, it is listed for everyone.
            answers.next = .permitted
            try await h.service.upsert(CatalogFixtures.publication("rec-a", hash: CatalogFixtures.hashA, title: "Take",
                                                                   manifest: officialManifest))
            XCTAssertEqual(try CatalogFixtures.attributes(of: try XCTUnwrap(h.sealer.envelopeSeals.last).ztdf), [officialFQN])
            XCTAssertEqual(answers.asked.count, 6, "\(answer): one question for the whole listing")
        }
        // Turned off, the audience is the campaign's again, with nothing asked.
        let answers = Answers(.denied)
        let h = try harness(answers, kept: CatalogFixtures.recordingManifest)
        h.choice.setChosen(false, sub: sub)
        try await h.service.upsert(CatalogFixtures.publication("rec-a", hash: CatalogFixtures.hashA, title: "Take",
                                                               manifest: CatalogFixtures.recordingManifest))
        XCTAssertEqual(try CatalogFixtures.attributes(of: try XCTUnwrap(h.sealer.envelopeSeals.last).ztdf), [campaignFQN])
        XCTAssertEqual(answers.asked, [])
    }

    func testRemovingOneRecordingOrAllNeverAsksThePlatform() async throws {
        for answer in [EveryoneAudienceAnswer.noAnswer, .denied] {
            for attribute in [officialFQN, campaignFQN] {
                let label = "\(answer), \(attribute)"
                let answers = Answers(answer)
                let manifest = CatalogFixtures.recordingManifest(attributes: [attribute])
                let h = try harness(answers, kept: manifest)
                let entries = [
                    try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA, title: "First take",
                                                    manifest: manifest, attributeFQNs: [attribute]),
                    try await CatalogFixtures.entry("rec-b", hash: CatalogFixtures.hashB, title: "Second take",
                                                    manifest: manifest, attributeFQNs: [attribute]),
                ]
                await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope(entries, attribute: attribute))

                try await h.service.remove(contentID: "rec-a")
                let afterRemoval = try unwrapped(try await h.stub.currentCatalog())
                XCTAssertEqual(afterRemoval.entries.map(\.contentID), ["rec-b"], label)
                let cleared = try await h.service.removeAll()
                XCTAssertTrue(cleared, label)
                let afterClear = try unwrapped(try await h.stub.currentCatalog())
                XCTAssertTrue(afterClear.entries.isEmpty, label)
                for seal in h.sealer.envelopeSeals {
                    XCTAssertEqual(try CatalogFixtures.attributes(of: seal.ztdf), [attribute], label)
                }
                XCTAssertEqual(answers.asked, [], label)
            }
        }
        // An envelope whose attribute can't be kept is sealed for what the sign-in gives, and that asks nothing either.
        let answers = Answers(.noAnswer)
        let h = try harness(answers, kept: CatalogFixtures.recordingManifest)
        let entry = try await CatalogFixtures.entry("rec-a", hash: CatalogFixtures.hashA, title: "First take",
                                                    manifest: CatalogFixtures.recordingManifest, attributeFQNs: [campaignFQN])
        await h.stub.setPointer(seq: 2, envelope: try await CatalogFixtures.envelope(
            [entry], attribute: CatalogEnvelope.officialAttributePrefix + Self.other))
        try await h.service.remove(contentID: "rec-a")
        XCTAssertEqual(try CatalogFixtures.attributes(of: try XCTUnwrap(h.sealer.envelopeSeals.last).ztdf), [campaignFQN])
        XCTAssertEqual(answers.asked, [])
    }

    func testTheNodesRefusalDropsTheKeptPermit() async throws {
        let answers = Answers(.permitted)
        let h = try harness(answers, kept: officialManifest)
        let publication = CatalogFixtures.publication("rec-a", hash: CatalogFixtures.hashA, title: "Take", manifest: officialManifest)
        // Another refusal keeps it.
        await h.stub.failV2Puts(status: 503, error: "unavailable", times: 1)
        await expect(.httpFailure(503, "unavailable")) { try await h.service.upsert(publication) }
        await h.stub.failV2Puts(status: 403, error: "catalog attribute not permitted", times: 1)
        await expect(.everyoneNotPermitted) { try await h.service.upsert(publication) }
        XCTAssertEqual(answers.asked.count, 1)
        // The next listing asks again, and stops before the prompt when the platform says no by now.
        let prompts = h.passkey.count
        answers.next = .denied
        await expect(.everyoneNotPermitted) { try await h.service.upsert(publication) }
        XCTAssertEqual(answers.asked.count, 2)
        XCTAssertEqual(h.passkey.count, prompts)
    }
}
