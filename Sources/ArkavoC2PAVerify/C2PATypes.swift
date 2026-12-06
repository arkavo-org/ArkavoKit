import Foundation

/// [IPTC digital source types](https://cv.iptc.org/newscodes/digitalsourcetype/) for the
/// manifest's `c2pa.created` action, named as arkavo-rs takes them (arkavo-rs#129).
public enum C2PADigitalSourceType: String, Codable, Sendable, CaseIterable {
    /// Captured from real life with a digital camera or recording device
    case digitalCapture
    /// Captured from real life, then merged from several frames by signal processing or
    /// non-generative AI, as HDR does
    case computationalCapture
    /// A composite of captures of real life
    case compositeCapture
    /// What a screen showed
    case screenCapture
    /// A live recording of a virtual event, made of synthetic and optionally captured elements
    case virtualRecording
    /// A composite of elements of any kind
    case composite
    /// A composite with at least one synthetic element
    case compositeSynthetic
    /// A composite that includes generative AI output
    case compositeWithTrainedAlgorithmicMedia
    /// Made by generative AI from sampled training data
    case trainedAlgorithmicMedia
    /// Made by an algorithm without sampled training data
    case algorithmicMedia
    /// Captured, then slightly enhanced or corrected by an algorithm
    case algorithmicallyEnhanced
    /// A representation of data, such as a chart
    case dataDrivenMedia
    /// Made by a person with digital tools
    case digitalCreation
    /// Edited by a person
    case humanEdits
    /// Slightly edited by a person
    case minorHumanEdits
    /// Digitised from a film negative
    case negativeFilm
    /// Digitised from a film positive
    case positiveFilm
    /// Digitised from a print
    case print

    /// The term's IPTC URI, as the manifest carries it
    public var uri: String { "http://cv.iptc.org/newscodes/digitalsourcetype/\(rawValue)" }

    /// Whether the content is generative AI output, as the server's `ai_generated` means it
    public var isAIGenerated: Bool {
        self == .trainedAlgorithmicMedia || self == .compositeWithTrainedAlgorithmicMedia
    }
}

/// Byte range left out of the content hash; `end` is exclusive.
public struct C2PAExclusionRange: Codable, Equatable, Sendable {
    public let start: UInt64
    public let end: UInt64
    public let boxType: String?

    public init(start: UInt64, end: UInt64, boxType: String? = nil) {
        self.start = start
        self.end = end
        self.boxType = boxType
    }

    enum CodingKeys: String, CodingKey {
        case start
        case end
        case boxType = "box_type"
    }
}

/// One member entry's digest in a collection-hash package (such as a ZIP or protected `.tdf`).
public struct C2PACollectionHashEntry: Codable, Equatable, Sendable {
    /// Archive-relative URI/path of the member entry (for example `"0.payload"`).
    public let uri: String
    /// Hex-encoded digest of the entry's bytes.
    public let hash: String
    /// Digest algorithm name (for example `"sha256"`). Nil lets the server default to SHA-256.
    public let algorithm: String?

    public init(uri: String, hash: String, algorithm: String? = nil) {
        self.uri = uri
        self.hash = hash
        self.algorithm = algorithm
    }

    enum CodingKeys: String, CodingKey {
        case uri
        case hash
        case algorithm = "alg"
    }
}

/// Signing certificate identity reported by `/c2pa/v1/validate`.
public struct C2PASignerIdentity: Codable, Equatable, Sendable {
    /// Subject of the signing certificate (common name or distinguished name).
    public let subject: String?
    /// Issuer of the signing certificate.
    public let issuer: String?

    public init(subject: String? = nil, issuer: String? = nil) {
        self.subject = subject
        self.issuer = issuer
    }
}

/// Validation status of a manifest's parent ingredient. Only `.valid` lets the overall
/// verdict be `.valid`.
public enum C2PAParentIngredientStatus: String, Codable, Equatable, Sendable {
    case valid
    case invalid
    /// The server reported no status, "unknown", or one this kit doesn't recognise
    case unknown
}

/// Validation details for a manifest's parent ingredient.
public struct C2PAParentIngredient: Equatable, Sendable {
    public let title: String?
    public let validationStatus: C2PAParentIngredientStatus
    public let errors: [String]
    public let digitalSourceType: C2PADigitalSourceType?

    public init(
        title: String? = nil,
        validationStatus: C2PAParentIngredientStatus = .unknown,
        errors: [String] = [],
        digitalSourceType: C2PADigitalSourceType? = nil
    ) {
        self.title = title
        self.validationStatus = validationStatus
        self.errors = errors
        self.digitalSourceType = digitalSourceType
    }
}

/// One action in a manifest's provenance chain, as `/c2pa/v1/validate` reports it.
public struct C2PAProvenanceAction: Sendable, Equatable {
    /// The action without its `c2pa.` prefix, e.g. `created`
    public let action: String
    public let actor: String
    /// The action's `when`, as written in the manifest
    public let timestamp: String?
    public let software: String?

    public init(action: String, actor: String, timestamp: String? = nil, software: String? = nil) {
        self.action = action
        self.actor = actor
        self.timestamp = timestamp
        self.software = software
    }
}

/// What a manifest says about the asset, whether or not it verified.
public struct C2PAProvenance: Sendable, Equatable {
    public let creator: String?
    /// When the manifest was signed, from its trusted timestamp; nil without one
    public let signedAt: Date?
    /// `signedAt` as the server reported it, kept in case it doesn't parse
    public let signedAtText: String?
    public let aiGenerated: Bool?
    /// The `c2pa.created` action's source type; nil when absent or not a term this kit lists
    public let digitalSourceType: C2PADigitalSourceType?
    public let actions: [C2PAProvenanceAction]
    /// Signing certificate identity (subject and issuer), when reported by the server.
    public let signer: C2PASignerIdentity?
    /// Parent ingredient validation status and source type, when present.
    public let parentIngredient: C2PAParentIngredient?
    /// Whether the manifest's RFC 3161 timestamp was verified against trusted TSA anchors.
    /// Defaults to `false` when the server omits the field or no trusted timestamp exists.
    public let timestampTrusted: Bool

    public init(
        creator: String? = nil,
        signedAt: Date? = nil,
        signedAtText: String? = nil,
        aiGenerated: Bool? = nil,
        digitalSourceType: C2PADigitalSourceType? = nil,
        actions: [C2PAProvenanceAction] = [],
        signer: C2PASignerIdentity? = nil,
        parentIngredient: C2PAParentIngredient? = nil,
        timestampTrusted: Bool = false
    ) {
        self.creator = creator
        self.signedAt = signedAt
        self.signedAtText = signedAtText
        self.aiGenerated = aiGenerated
        self.digitalSourceType = digitalSourceType
        self.actions = actions
        self.signer = signer
        self.parentIngredient = parentIngredient
        self.timestampTrusted = timestampTrusted
    }
}

/// The unified outcome of verifying a C2PA manifest: signature, certificate chain,
/// hard binding (data or collection hash), and parent ingredient validation.
public enum C2PAVerification: Sendable, Equatable {
    /// The asset has no C2PA manifest box
    case noManifest
    /// The manifest's signature, chain and hard binding verified, and its parent ingredient,
    /// if the server reported one, verified as `.valid`
    case valid(C2PAProvenance)
    /// The asset has a manifest that did not verify, or its container/manifest box is malformed
    case invalid(errors: [String], provenance: C2PAProvenance)
}

/// Optional validation parameters for custom trust anchors and validation time
/// (required by the C2PA Conformance Program v0.2 crJSON harness).
///
/// `verify` throws `C2PAVerifierError.optionsNotApplied` unless the server's response
/// confirms, in `applied_options`, every option set here. Apps should pass nil.
public struct C2PAVerificationOptions: Sendable, Equatable {
    /// PEM-encoded C2PA trust list anchors. Nil uses the server's configured anchors.
    public let trustAnchorsPEM: String?
    /// PEM-encoded TSA trust list anchors. Nil uses the server's configured TSA anchors.
    public let tsaTrustAnchorsPEM: String?
    /// RFC 3339 validation timestamp (e.g. `"2026-10-25T17:30:00Z"`). Nil validates at current time.
    public let validationTime: String?

    public init(
        trustAnchorsPEM: String? = nil,
        tsaTrustAnchorsPEM: String? = nil,
        validationTime: String? = nil
    ) {
        self.trustAnchorsPEM = trustAnchorsPEM
        self.tsaTrustAnchorsPEM = tsaTrustAnchorsPEM
        self.validationTime = validationTime
    }
}

/// Errors thrown by `C2PAVerifier` when a verification request cannot be completed.
public enum C2PAVerifierError: Error, LocalizedError, Equatable, Sendable {
    /// Refused to send a verification request over an insecure (non-HTTPS, non-loopback) URL.
    case insecureServerURL(URL)
    /// Refused an HTTP redirect from the validation endpoint.
    case redirectRefused(statusCode: Int)
    /// The validation server returned a non-200 HTTP status.
    case server(statusCode: Int, message: String)
    /// The validation server's response could not be decoded or was not an HTTP response.
    case invalidResponse(String)
    /// Caller supplied an invalid verification parameter (e.g., malformed RFC 3339 validation time).
    case invalidInput(String)
    /// The asset has no C2PA manifest (thrown by `verifyCRJSON(_:options:)`).
    case noManifest
    /// The asset container or manifest box is locally malformed (thrown by `verifyCRJSON(_:options:)`).
    case malformedAsset(String)
    /// The server did not confirm, in its `applied_options`, that it validated with these
    /// request options (`trust_anchors`, `tsa_trust_anchors`, `validation_time`). A server
    /// that doesn't support an option ignores it, so its verdict is not the one asked for.
    case optionsNotApplied([String])

    public var errorDescription: String? {
        switch self {
        case .insecureServerURL(let url):
            return "Refusing to verify over insecure URL scheme: \(url.scheme ?? "missing")"
        case .redirectRefused(let statusCode):
            return "C2PA verification refused HTTP redirect (HTTP \(statusCode))"
        case .server(let statusCode, let message):
            return "C2PA verification server error (HTTP \(statusCode)): \(message)"
        case .invalidResponse(let message):
            return "Invalid C2PA verification response: \(message)"
        case .invalidInput(let message):
            return "Invalid C2PA verification input: \(message)"
        case .noManifest:
            return "Asset contains no C2PA manifest"
        case .malformedAsset(let reason):
            return "Malformed C2PA asset: \(reason)"
        case .optionsNotApplied(let options):
            return "The validation server did not confirm it applied: \(options.joined(separator: ", "))"
        }
    }
}
