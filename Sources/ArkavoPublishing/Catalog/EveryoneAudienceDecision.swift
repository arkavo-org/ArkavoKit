import Foundation

/// What the platform says about an account publishing for everyone signed in to Arkavo.
public enum EveryoneAudienceAnswer: Equatable, Sendable {
    /// A 200 with exactly `DECISION_PERMIT`.
    case permitted
    /// A 200 with exactly `DECISION_DENY`. It can be temporary.
    case denied
    /// Anything else: the platform couldn't be reached, answered another status or an unreadable body, or there was
    /// nothing to ask with. It says nothing about the account.
    case noAnswer
}

/// Asks the platform whether the signed-in account may publish under its own official attribute, with the
/// account's session token and nothing else: the platform reads the person from the token. The node decides when a
/// catalog is saved.
///
/// Ask it through `EveryoneAudiencePermission`, which decides what is asked when, and what is kept.
public struct EveryoneAudienceDecision: Sendable {
    /// How long the request may go without data before it counts as no answer.
    static let timeout: TimeInterval = 10

    /// The platform's GetDecision route.
    let url: URL
    let transport: PublishingTransport
    /// The stored session token, read for each question.
    let token: @Sendable () async -> String?
    let now: @Sendable () -> Date
    let log: PublishingLog

    /// - Parameter platformURL: The platform that serves the KAS (`TrustedKAS.platformURL`).
    /// - Parameter transport: It must not follow redirects or keep cookies (`OpenTDFCatalogKASClient.makeSession()`).
    public init(platformURL: URL, transport: PublishingTransport, token: @escaping @Sendable () async -> String?,
                now: @escaping @Sendable () -> Date = { Date() }, log: PublishingLog = .silent) {
        url = platformURL.appendingPathComponent("authorization.v2.AuthorizationService/GetDecision")
        self.transport = transport
        self.token = token
        self.now = now
        self.log = log
    }

    /// The platform's answer for the account `sub`. Nothing is sent without an unexpired token of that very account,
    /// compared byte for byte, or for an id that can have no official attribute. Runs off the main actor.
    @concurrent
    public func answer(for sub: String) async -> EveryoneAudienceAnswer {
        guard let attribute = CatalogAudience.officialAttribute(subject: sub) else {
            log("Everyone audience: the account can have no official attribute; not asked")
            return .noAnswer
        }
        guard let token = await token(), let holder = CWTSubject.sub(fromToken: token), holder.utf8.elementsEqual(sub.utf8),
              CWTSubject.isUnexpired(token, now: Int64(now().timeIntervalSince1970)) else {
            log("Everyone audience: no usable session token for the account; not asked")
            return .noAnswer
        }
        do {
            let (data, response) = try await transport.send(
                try Self.request(url: url, attribute: attribute, token: token), within: .small)
            guard response.statusCode == 200 else {
                log("Everyone audience: the platform refused the question; no answer")
                return .noAnswer
            }
            return Self.answer(from: data)
        } catch {
            log("Everyone audience: the platform couldn't be asked; no answer")
            return .noAnswer
        }
    }

    /// The request: about the token's own holder, one action and one attribute value.
    static func request(url: URL, attribute: String, token: String) throws -> URLRequest {
        var request = URLRequest.http3(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "entityIdentifier": ["withRequestToken": true],
            "action": ["name": "publish"],
            "resource": ["attributeValues": ["fqns": [attribute]]],
        ], options: [.sortedKeys, .withoutEscapingSlashes])
        return request
    }

    /// The answer in a 200's body, `{"decision":{"decision":"DECISION_PERMIT", …}}`: only the two exact names count.
    static func answer(from body: Data) -> EveryoneAudienceAnswer {
        struct Body: Decodable {
            struct ResourceDecision: Decodable {
                let decision: String
            }
            let decision: ResourceDecision
        }
        switch (try? JSONDecoder().decode(Body.self, from: body))?.decision.decision {
        case "DECISION_PERMIT": return .permitted
        case "DECISION_DENY": return .denied
        default: return .noAnswer
        }
    }
}
