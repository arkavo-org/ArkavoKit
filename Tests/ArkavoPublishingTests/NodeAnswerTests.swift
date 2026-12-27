import ArkavoCatalog
import XCTest
@testable import ArkavoPublishing

/// Answers of the node that are larger, slower or other than its routes' own. None fills this device's memory, holds a
/// publish up for good, or is read as something the node didn't say.
@MainActor
final class NodeAnswerTests: XCTestCase {
    private typealias Slot = PublisherHarness.Slot

    private let sub = TestTokens.sub

    private enum Answer: CaseIterable {
        /// A body without an end.
        case endless
        /// A body that stops after a byte, and never ends.
        case stalled
    }

    private func harness() async throws -> PublisherHarness {
        let h = PublisherHarness(for: self)
        await h.stub.setBlobSizes([PublisherHarness.size])
        await h.stub.setPointer(seq: 4, envelope: try await CatalogFixtures.envelope([try await CatalogFixtures.entry("rec-b")]))
        return h
    }

    /// Answers the requests of `route` (`METHOD /path-prefix`) with `answer`. The time of a stalled one runs out.
    private func answer(_ route: String, of h: PublisherHarness, with answer: Answer) {
        let isStalled = Slot(false)
        h.wire.instead { request in
            guard "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")".hasPrefix(route) else { return nil }
            switch answer {
            case .endless: return .endless(to: request)
            case .stalled:
                isStalled.value = true
                return .stalled(to: request)
            }
        }
        h.wire.limits { _ in
            while !isStalled.value { try await Task.sleep(for: .milliseconds(1)) }
        }
    }

    func testAnAnswerWithoutAnEndIsNoAnswer() async throws {
        for answer in Answer.allCases {
            let expected: [(route: String, before: IrohPublishError?, atCommit: IrohPublishError?)] = [
                ("GET /node", .serviceUnreachable, nil),
                ("GET /v2/catalogs/", nil, answer == .endless ? .catalogUnreadable : .serviceUnreachable),
                ("GET /catalog-documents/", nil, .catalogUnreadable),
                ("PUT /v2/catalogs/", nil, .outcomeUnknown),
            ]
            for (route, before, atCommit) in expected {
                let h = try await harness()
                self.answer(route, of: h, with: answer)
                let outcome = await h.publish()
                XCTAssertEqual(outcome.beforeCommit ?? outcome.atCommit?.error, before ?? atCommit, "\(answer), \(route): \(outcome)")
                XCTAssertEqual(h.passkey.prompts.count, atCommit == .outcomeUnknown ? 1 : 0, "\(answer), \(route)")
            }
        }
    }

    /// A refusal's page, however long it is: the status is the answer, and what says why is missing.
    func testARefusalWithoutAnEndReadsByItsStatus() async throws {
        let expected: [(route: String, status: Int, error: IrohPublishError, atCommit: Bool)] = [
            ("GET /node", 503, .serviceUnreachable, false),
            ("GET /v2/catalogs/", 401, .signInExpired, false),
            ("GET /v2/catalogs/", 403, .notAccepted, false),
            ("GET /v2/catalogs/", 503, .serviceUnreachable, false),
            ("PUT /v2/catalogs/", 401, .signInExpired, true),
            ("PUT /v2/catalogs/", 403, .notAccepted, true),
            ("PUT /v2/catalogs/", 503, .serviceUnreachable, true),
        ]
        for (route, status, error, atCommit) in expected {
            var outcomes: [String] = []
            for body in [nil, Data()] {
                let h = try await harness()
                h.wire.instead { request in
                    guard "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")".hasPrefix(route) else { return nil }
                    return .parts(status, to: request) { body == nil ? Data(repeating: 0x20, count: 4_096) : nil }
                }
                let outcome = await h.publish()
                XCTAssertEqual(outcome.atCommit != nil, atCommit, "\(route) \(status): \(outcome)")
                XCTAssertEqual(outcome.atCommit?.error ?? outcome.beforeCommit, error, "\(route) \(status)")
                outcomes.append("\(outcome)")
            }
            XCTAssertEqual(outcomes.first, outcomes.last, "\(route) \(status): as one without a page")
        }
    }

    /// An upload to list later, from a publish the node didn't save.
    private func unlisted(_ h: PublisherHarness) async throws -> UnlistedPublication {
        await h.stub.failV2Puts(status: 503, error: "storage unavailable", times: 1)
        let outcome = await h.publish()
        return try XCTUnwrap(outcome.atCommit?.unlisted, "\(outcome)")
    }

    private func listFailure(_ h: PublisherHarness, _ unlisted: UnlistedPublication) async -> IrohPublishError? {
        do {
            _ = try await h.publisher.list(unlisted)
            return nil
        } catch {
            return error as? IrohPublishError ?? (error as? CatalogCommitFailure)?.error
        }
    }

    /// Only a 404 says that an archive has to be uploaded again: it can be gigabytes.
    func testOnlyANotFoundSaysThatTheNodeDoesntHoldTheArchive() async throws {
        let size = PublisherHarness.size
        let held = #"{"hash":"\#(PublisherHarness.hash)","size":\#(size)}"#
        let other = #"{"hash":"\#(String(repeating: "0", count: 64))","size":\#(size)}"#
        let answers: [(Int, String)] = [400, 401, 403, 410, 429, 500, 503].map { ($0, #"{"error":"no"}"#) }
            + [(200, ""), (200, "[]"), (200, other), (204, held), (302, held)]
        let h = try await harness()
        let unlisted = try await unlisted(h)
        for (status, body) in answers {
            h.wire.instead { request in
                guard request.url?.path.hasPrefix("/blobs/") == true else { return nil }
                let head = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                return .whole(Data(body.utf8), head)
            }
            let failure = await listFailure(h, unlisted)
            XCTAssertEqual(failure, .serviceUnreachable, "\(status) \(body)")
        }
        for answer in Answer.allCases {
            self.answer("GET /blobs/", of: h, with: answer)
            let failure = await listFailure(h, unlisted)
            XCTAssertEqual(failure, .serviceUnreachable, "\(answer)")
        }
        h.wire.limits { _ in try await Task.sleep(for: .seconds(600)) }
        h.wire.instead { request in
            guard request.url?.path.hasPrefix("/blobs/") == true else { return nil }
            return .whole(Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
        let failure = await listFailure(h, unlisted)
        XCTAssertEqual(failure, .payloadNotIngested)
        h.wire.instead { _ in nil }
        let listed = await listFailure(h, unlisted)
        XCTAssertNil(listed, "the archive is there after all")
    }
}
