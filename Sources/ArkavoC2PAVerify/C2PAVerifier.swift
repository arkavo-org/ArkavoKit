import CryptoKit
import Foundation

/// Session delegate that refuses all HTTP redirects for verification requests.
final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Verifies C2PA manifests through the arkavo-rs `POST /c2pa/v1/validate` endpoint.
///
/// - `hasManifest(_:)` performs a local BMFF box-header scan with no network traffic.
/// - `verify(_:options:)` parses any spec-conformant ISO BMFF container locally and sends
///   only the extracted JUMBF manifest store, content hash, and exclusion range.
/// - Caller-hash `verify(manifestStore:...)` overloads verify caller-computed data hashes
///   or collection hashes (for ZIP / `.tdf` packages) without parsing the caller's package.
/// - Network requests occur strictly inside `verify` / `verifyCRJSON` (never in `init` or
///   `hasManifest`), require HTTPS (or loopback HTTP for local testing), and refuse redirects.
public struct C2PAVerifier: Sendable {
    public static let defaultServerURL = URL(string: "https://platform.arkavo.net")!

    /// Transport closure for dependency injection and testing.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// Hardened default session: ephemeral storage, TLS 1.3 minimum, no cookies,
    /// no cache, and a delegate that refuses all HTTP redirects.
    public static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv13
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(
            configuration: configuration,
            delegate: NoRedirectSessionDelegate(),
            delegateQueue: nil
        )
    }()

    /// Largest manifest box `verify(_:)` reads into memory. Manifests from third-party
    /// signers can carry thumbnails and ingredient manifests.
    static let maxBoxSize: UInt64 = 16 * 1024 * 1024
    static let readChunkSize = 1024 * 1024

    public let serverURL: URL
    let session: URLSession?
    private let transport: Transport

    public init(
        serverURL: URL = Self.defaultServerURL,
        session: URLSession = Self.defaultSession
    ) {
        self.serverURL = serverURL
        self.session = session
        self.transport = { request in
            try await session.data(for: request)
        }
    }

    public init(
        serverURL: URL = Self.defaultServerURL,
        transport: @escaping Transport
    ) {
        self.serverURL = serverURL
        self.session = nil
        self.transport = transport
    }

    /// Whether `url` uses HTTPS (or plain HTTP to loopback for local testing).
    public static func isSecureTransportURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        if scheme == "https" {
            guard let host = url.host, !host.isEmpty else { return false }
            return true
        }
        guard scheme == "http", let host = url.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    /// Whether `text` is a valid RFC 3339 date-time string (e.g. `2026-10-25T17:30:00Z`).
    public static func isValidRFC3339(_ text: String) -> Bool {
        parseRFC3339(text) != nil
    }

    /// Parses a strict RFC 3339 date-time string into a `Date`.
    public static func parseRFC3339(_ text: String) -> Date? {
        let chars = Array(text)
        // Minimum length: YYYY-MM-DDTHH:MM:SSZ = 20 chars
        guard chars.count >= 20 else { return nil }
        guard chars[4] == "-", chars[7] == "-",
              (chars[10] == "T" || chars[10] == "t"),
              chars[13] == ":", chars[16] == ":"
        else { return nil }

        guard let year = parseDigits(chars, 0..<4),
              let month = parseDigits(chars, 5..<7),
              let day = parseDigits(chars, 8..<10),
              let hour = parseDigits(chars, 11..<13),
              let minute = parseDigits(chars, 14..<16),
              let second = parseDigits(chars, 17..<19)
        else { return nil }

        guard (1...12).contains(month),
              (1...daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...60).contains(second)
        else { return nil }

        var idx = 19
        var fractionalSeconds = 0.0
        if idx < chars.count, chars[idx] == "." {
            idx += 1
            let fracStart = idx
            while idx < chars.count, chars[idx].isASCII, chars[idx].isNumber {
                idx += 1
            }
            guard idx > fracStart else { return nil }
            let fracString = "0." + String(chars[fracStart..<idx])
            guard let frac = Double(fracString) else { return nil }
            fractionalSeconds = frac
        }

        let offsetSeconds: Int
        guard idx < chars.count else { return nil }
        if chars[idx] == "Z" || chars[idx] == "z" {
            guard idx + 1 == chars.count else { return nil }
            offsetSeconds = 0
        } else if chars[idx] == "+" || chars[idx] == "-" {
            guard idx + 6 == chars.count, chars[idx + 3] == ":" else { return nil }
            guard let tzHour = parseDigits(chars, (idx + 1)..<(idx + 3)),
                  let tzMinute = parseDigits(chars, (idx + 4)..<(idx + 6)),
                  (0...23).contains(tzHour),
                  (0...59).contains(tzMinute)
            else { return nil }
            let sign = chars[idx] == "+" ? 1 : -1
            offsetSeconds = sign * (tzHour * 3600 + tzMinute * 60)
        } else {
            return nil
        }

        // Read the fields as UTC, then take the offset off arithmetically: TimeZone(secondsFromGMT:)
        // refuses offsets beyond ±18 hours, which RFC 3339 allows up to ±23:59.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = min(second, 59)
        guard let base = calendar.date(from: components) else { return nil }
        let extra = (second == 60 ? 1.0 : 0.0) + fractionalSeconds
        return base.addingTimeInterval(extra - Double(offsetSeconds))
    }

    // MARK: - Local inspection

    /// Whether the file has a C2PA manifest box, even if the file is damaged after it.
    /// Reads only box headers; never uses the network.
    public static func hasManifest(_ file: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try BMFFBox.scan(handle).boxes.contains(where: \.isC2PAManifest)
    }

    // MARK: - File-based verification (Creator & BMFF assets)

    /// Verifies a spec-conformant ISO BMFF file (`.mov`, `.mp4`, `.m4a`) with the
    /// validation server. Only the JUMBF manifest store, SHA-256 of the bytes outside
    /// the manifest box, and the box's exclusion range leave the device.
    ///
    /// Supports C2PA `uuid` manifest boxes at any spec-valid top-level position and
    /// padded manifest boxes. Truncated/malformed BMFF boxes, missing manifest stores,
    /// non-zero trailing garbage inside the box, or oversized boxes are rejected locally
    /// as `.invalid` before making any network call.
    public func verify(
        _ file: URL,
        options: C2PAVerificationOptions? = nil
    ) async throws -> C2PAVerification {
        switch try extractBMFFManifest(from: file) {
        case .noManifest:
            return .noManifest
        case .malformed(let reason):
            return Self.malformed(reason)
        case .extracted(let manifestStore, let contentHash, let exclusionRange):
            return try await validate(
                requestBody: ValidateRequest(
                    manifest: manifestStore.base64EncodedString(),
                    contentHash: contentHash,
                    exclusionRanges: [exclusionRange],
                    collectionHashes: nil,
                    options: options,
                    responseFormat: nil
                ),
                options: options
            )
        }
    }

    // MARK: - Caller-computed hashes verification (iOS viewer / ZIP / .tdf)

    /// Verifies a manifest store against a caller-computed data hash and exclusion ranges.
    /// The verifier never parses the caller's asset or package.
    public func verify(
        manifestStore: Data,
        contentHash: String,
        exclusionRanges: [C2PAExclusionRange],
        options: C2PAVerificationOptions? = nil
    ) async throws -> C2PAVerification {
        guard C2PAManifestBox.isManifestStore(manifestStore) else {
            return Self.malformed("manifest store is not a valid JUMBF superbox")
        }
        guard !contentHash.isEmpty else {
            return Self.malformed("content hash must not be empty")
        }
        return try await validate(
            requestBody: ValidateRequest(
                manifest: manifestStore.base64EncodedString(),
                contentHash: contentHash,
                exclusionRanges: exclusionRanges,
                collectionHashes: nil,
                options: options,
                responseFormat: nil
            ),
            options: options
        )
    }

    /// Verifies a manifest store against caller-computed collection hashes (for ZIP or
    /// protected `.tdf` packages). The verifier never parses the caller's archive.
    ///
    /// - Parameter zipCentralDirectoryHash: Hex digest of the ZIP central directory, for a
    ///   manifest whose `c2pa.hash.collection.data` binds it (`zip_central_directory_hash`).
    ///   The server refuses a manifest that binds it when this is nil, and one that doesn't
    ///   when it is given.
    public func verify(
        manifestStore: Data,
        collectionHashes: [C2PACollectionHashEntry],
        zipCentralDirectoryHash: String? = nil,
        options: C2PAVerificationOptions? = nil
    ) async throws -> C2PAVerification {
        guard C2PAManifestBox.isManifestStore(manifestStore) else {
            return Self.malformed("manifest store is not a valid JUMBF superbox")
        }
        guard !collectionHashes.isEmpty else {
            return Self.malformed("collection hashes must not be empty")
        }
        guard zipCentralDirectoryHash?.isEmpty != true else {
            return Self.malformed("zip central directory hash must not be empty")
        }
        return try await validate(
            requestBody: ValidateRequest(
                manifest: manifestStore.base64EncodedString(),
                contentHash: nil,
                exclusionRanges: nil,
                collectionHashes: collectionHashes,
                zipCentralDirectoryHash: zipCentralDirectoryHash,
                options: options,
                responseFormat: nil
            ),
            options: options
        )
    }

    /// Convenience overload accepting a URI-to-SHA-256-hex dictionary for collection-hash
    /// packages (sorted deterministically by URI).
    public func verify(
        manifestStore: Data,
        collectionHashes: [String: String],
        zipCentralDirectoryHash: String? = nil,
        options: C2PAVerificationOptions? = nil
    ) async throws -> C2PAVerification {
        let entries = collectionHashes.keys.sorted().map { uri in
            C2PACollectionHashEntry(uri: uri, hash: collectionHashes[uri] ?? "")
        }
        return try await verify(
            manifestStore: manifestStore,
            collectionHashes: entries,
            zipCentralDirectoryHash: zipCentralDirectoryHash,
            options: options
        )
    }

    // MARK: - crJSON conformance verification

    /// Verifies a BMFF asset through `/c2pa/v1/validate` and returns the C2PA Conformance
    /// Program v0.2 `crJSON` document as UTF-8 JSON bytes.
    public func verifyCRJSON(
        _ file: URL,
        options: C2PAVerificationOptions? = nil
    ) async throws -> Data {
        switch try extractBMFFManifest(from: file) {
        case .noManifest:
            throw C2PAVerifierError.noManifest
        case .malformed(let reason):
            throw C2PAVerifierError.malformedAsset(reason)
        case .extracted(let manifestStore, let contentHash, let exclusionRange):
            return try await verifyCRJSON(
                manifestStore: manifestStore,
                contentHash: contentHash,
                exclusionRanges: [exclusionRange],
                options: options
            )
        }
    }

    /// Verifies caller-computed data hashes through `/c2pa/v1/validate` and returns `crJSON`.
    public func verifyCRJSON(
        manifestStore: Data,
        contentHash: String,
        exclusionRanges: [C2PAExclusionRange],
        options: C2PAVerificationOptions? = nil
    ) async throws -> Data {
        guard C2PAManifestBox.isManifestStore(manifestStore) else {
            throw C2PAVerifierError.malformedAsset("manifest store is not a valid JUMBF superbox")
        }
        guard !contentHash.isEmpty else {
            throw C2PAVerifierError.invalidInput("content hash must not be empty")
        }
        return try await validateCRJSON(
            requestBody: ValidateRequest(
                manifest: manifestStore.base64EncodedString(),
                contentHash: contentHash,
                exclusionRanges: exclusionRanges,
                collectionHashes: nil,
                options: options,
                responseFormat: "crjson"
            ),
            options: options
        )
    }

    /// Verifies caller-computed collection hashes through `/c2pa/v1/validate` and returns `crJSON`.
    public func verifyCRJSON(
        manifestStore: Data,
        collectionHashes: [C2PACollectionHashEntry],
        zipCentralDirectoryHash: String? = nil,
        options: C2PAVerificationOptions? = nil
    ) async throws -> Data {
        guard C2PAManifestBox.isManifestStore(manifestStore) else {
            throw C2PAVerifierError.malformedAsset("manifest store is not a valid JUMBF superbox")
        }
        guard !collectionHashes.isEmpty else {
            throw C2PAVerifierError.invalidInput("collection hashes must not be empty")
        }
        guard zipCentralDirectoryHash?.isEmpty != true else {
            throw C2PAVerifierError.invalidInput("zip central directory hash must not be empty")
        }
        return try await validateCRJSON(
            requestBody: ValidateRequest(
                manifest: manifestStore.base64EncodedString(),
                contentHash: nil,
                exclusionRanges: nil,
                collectionHashes: collectionHashes,
                zipCentralDirectoryHash: zipCentralDirectoryHash,
                options: options,
                responseFormat: "crjson"
            ),
            options: options
        )
    }

    // MARK: - BMFF Extraction

    private enum BMFFExtraction {
        case noManifest
        case malformed(String)
        case extracted(manifestStore: Data, contentHash: String, exclusionRange: C2PAExclusionRange)
    }

    private func extractBMFFManifest(from file: URL) throws -> BMFFExtraction {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let scan = try BMFFBox.scan(handle)
        let c2paBoxes = scan.boxes.filter(\.isC2PAManifest)
        guard !c2paBoxes.isEmpty else {
            return .noManifest
        }
        guard scan.isComplete else {
            return .malformed("the file is damaged: its boxes don't end at the end of the file")
        }
        guard scan.boxes.contains(where: { $0.type == "ftyp" || $0.type == "moov" }) else {
            return .malformed("the file is not a valid ISO BMFF container")
        }

        var matches: [(range: Range<UInt64>, store: Data)] = []
        for box in c2paBoxes {
            let effectiveSize = box.size == 0 ? (scan.fileSize - box.offset) : box.size
            guard effectiveSize <= Self.maxBoxSize else {
                return .malformed("the C2PA manifest box is \(effectiveSize) bytes")
            }
            try handle.seek(toOffset: box.offset)
            guard let boxData = try handle.read(upToCount: Int(effectiveSize)),
                  boxData.count == Int(effectiveSize)
            else {
                return .malformed("the C2PA box could not be read completely")
            }
            switch Self.parseC2PABox(boxData) {
            case .manifest(let store):
                matches.append((box.offset..<(box.offset + effectiveSize), store))
            case .merkle:
                continue
            case .malformed(let reason):
                return .malformed(reason)
            }
        }

        guard let match = matches.first else {
            return .malformed("the C2PA box holds no manifest store")
        }
        guard matches.count == 1 else {
            return .malformed("multiple C2PA manifest boxes are not supported")
        }

        let contentHash = try Self.sha256Hex(of: handle, size: scan.fileSize, excluding: match.range)
        let exclusion = C2PAExclusionRange(
            start: match.range.lowerBound,
            end: match.range.upperBound,
            boxType: "uuid"
        )
        return .extracted(manifestStore: match.store, contentHash: contentHash, exclusionRange: exclusion)
    }

    private enum C2PABoxPayload {
        case manifest(Data)
        case merkle
        case malformed(String)
    }

    /// Parses a top-level C2PA `uuid` box (32-bit, 64-bit, or EOF-length header),
    /// extracts the JUMBF manifest store, and checks that any trailing bytes are zero padding.
    static func manifestStore(inBox box: Data) -> Data? {
        guard case .manifest(let store) = parseC2PABox(box) else { return nil }
        return store
    }

    private static func parseC2PABox(_ box: Data) -> C2PABoxPayload {
        let bytes = [UInt8](box)
        guard bytes.count >= 8 else { return .malformed("the C2PA box header is truncated") }
        guard bytes[4..<8].elementsEqual("uuid".utf8) else {
            return .malformed("expected a uuid box")
        }
        var offset = 8
        let rawSize = bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        if rawSize == 1 {
            guard bytes.count >= 16 else { return .malformed("the 64-bit C2PA box header is truncated") }
            offset = 16
        }
        guard offset + 16 + 4 <= bytes.count else {
            return .malformed("the C2PA box header is truncated")
        }
        guard Data(bytes[offset..<offset + 16]) == C2PAManifestBox.c2paUUID else {
            return .malformed("uuid box does not carry the C2PA extended type")
        }
        offset += 16 + 4  // extended type, version and flags

        guard let terminator = bytes[offset...].firstIndex(of: 0) else {
            return .malformed("the C2PA box purpose string is missing its terminator")
        }
        let purpose = String(decoding: bytes[offset..<terminator], as: UTF8.self)
        if purpose == "merkle" {
            return .merkle
        }
        guard purpose == "manifest" else {
            return .malformed("the C2PA box holds no manifest store")
        }
        offset = terminator + 1 + 8  // purpose + NUL + 8-byte merkle offset
        guard offset + 8 <= bytes.count else {
            return .malformed("the C2PA box holds no manifest store")
        }

        var size = bytes[offset..<offset + 4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        if size == 1 {
            guard offset + 16 <= bytes.count else {
                return .malformed("the JUMBF manifest store header is truncated")
            }
            size = bytes[offset + 8..<offset + 16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        }
        guard size >= 8, size <= UInt64(bytes.count - offset) else {
            return .malformed("the C2PA box holds a truncated manifest store")
        }
        let storeEnd = offset + Int(size)
        if storeEnd < bytes.count {
            guard bytes[storeEnd...].allSatisfy({ $0 == 0 }) else {
                return .malformed("the C2PA box contains non-zero trailing data after the manifest store")
            }
        }
        let store = Data(bytes[offset..<storeEnd])
        guard C2PAManifestBox.isManifestStore(store) else {
            return .malformed("the C2PA box holds no manifest store")
        }
        return .manifest(store)
    }

    private static func malformed(_ reason: String) -> C2PAVerification {
        .invalid(errors: [reason], provenance: C2PAProvenance())
    }

    /// SHA-256 of the file without `excluded`.
    private static func sha256Hex(of handle: FileHandle, size: UInt64, excluding excluded: Range<UInt64>) throws -> String {
        var hasher = SHA256()
        for range in [0..<excluded.lowerBound, excluded.upperBound..<size] where !range.isEmpty {
            try handle.seek(toOffset: range.lowerBound)
            var remaining = range.upperBound - range.lowerBound
            while remaining > 0 {
                let chunk = try autoreleasepool {
                    try handle.read(upToCount: Swift.min(Self.readChunkSize, Int(remaining)))
                }
                guard let chunk, !chunk.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                hasher.update(data: chunk)
                remaining -= UInt64(chunk.count)
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Server Communication

    private func sendRequest(_ body: ValidateRequest, options: C2PAVerificationOptions?) async throws -> Data {
        if let validationTime = options?.validationTime, !Self.isValidRFC3339(validationTime) {
            throw C2PAVerifierError.invalidInput("validation_time must be valid RFC 3339")
        }
        guard Self.isSecureTransportURL(serverURL) else {
            throw C2PAVerifierError.insecureServerURL(serverURL)
        }

        var request = URLRequest(url: serverURL.appendingPathComponent("c2pa/v1/validate"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else {
            throw C2PAVerifierError.invalidResponse("not an HTTP response")
        }
        if (300..<400).contains(http.statusCode) {
            throw C2PAVerifierError.redirectRefused(statusCode: http.statusCode)
        }
        guard http.statusCode == 200 else {
            let message = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw C2PAVerifierError.server(statusCode: http.statusCode, message: message)
        }
        return data
    }

    private func validate(
        requestBody: ValidateRequest,
        options: C2PAVerificationOptions?
    ) async throws -> C2PAVerification {
        let data = try await sendRequest(requestBody, options: options)
        let body: ValidateResponse
        do {
            body = try JSONDecoder().decode(ValidateResponse.self, from: data)
        } catch {
            throw C2PAVerifierError.invalidResponse("malformed validation response")
        }
        try Self.requireAppliedOptions(options, confirmed: body.appliedOptions)

        let signer: C2PASignerIdentity? = {
            if let s = body.signer, (s.subject != nil || s.issuer != nil) {
                return C2PASignerIdentity(subject: s.subject, issuer: s.issuer)
            }
            if body.signerSubject != nil || body.signerIssuer != nil {
                return C2PASignerIdentity(subject: body.signerSubject, issuer: body.signerIssuer)
            }
            return nil
        }()

        let parentIngredient: C2PAParentIngredient? = body.parentIngredient.map { parent in
            let status = parent.validationStatus.flatMap(C2PAParentIngredientStatus.init(rawValue:)) ?? .unknown
            return C2PAParentIngredient(
                title: parent.title,
                validationStatus: status,
                errors: parent.errors ?? [],
                digitalSourceType: parent.digitalSourceType.flatMap(C2PADigitalSourceType.init(rawValue:))
            )
        }

        let provenance = C2PAProvenance(
            creator: body.creator,
            signedAt: body.signedAt.flatMap(Self.parseRFC3339),
            signedAtText: body.signedAt,
            aiGenerated: body.aiGenerated,
            digitalSourceType: body.digitalSourceType.flatMap(C2PADigitalSourceType.init(rawValue:)),
            actions: (body.provenanceChain ?? []).map {
                C2PAProvenanceAction(action: $0.action, actor: $0.actor, timestamp: $0.timestamp, software: $0.software)
            },
            signer: signer,
            parentIngredient: parentIngredient,
            timestampTrusted: body.timestampTrusted ?? false
        )

        // Only a parent the server reports as valid lets the verdict be valid: a missing,
        // unrecognised or "unknown" status means the parent wasn't verified.
        var allErrors = body.errors ?? []
        if let parent = parentIngredient {
            switch parent.validationStatus {
            case .valid:
                break
            case .invalid:
                if parent.errors.isEmpty {
                    allErrors.append("Parent ingredient validation failed")
                } else {
                    for parentError in parent.errors where !allErrors.contains(parentError) {
                        allErrors.append(parentError)
                    }
                }
            case .unknown:
                allErrors.append(parent.title.map { "Parent ingredient \"\($0)\" was not verified" }
                    ?? "Parent ingredient was not verified")
            }
        }

        let overallValid = body.valid
            && allErrors.isEmpty
            && (parentIngredient.map { $0.validationStatus == .valid } ?? true)

        if overallValid {
            return .valid(provenance)
        }
        if allErrors.isEmpty {
            allErrors.append("Manifest validation failed")
        }
        return .invalid(errors: allErrors, provenance: provenance)
    }

    private func validateCRJSON(
        requestBody: ValidateRequest,
        options: C2PAVerificationOptions?
    ) async throws -> Data {
        let data = try await sendRequest(requestBody, options: options)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw C2PAVerifierError.invalidResponse("malformed crJSON response")
        }
        // The confirmation sits beside `crjson` in the wrapped form; a bare crJSON
        // document has none, so options sent with one fail closed.
        let confirmed = (try? JSONDecoder().decode(CRJSONEnvelope.self, from: data))?.appliedOptions
        try Self.requireAppliedOptions(options, confirmed: confirmed)
        if let nested = json["crjson"] as? [String: Any] {
            return try JSONSerialization.data(withJSONObject: nested, options: [.prettyPrinted, .sortedKeys])
        }
        if json["manifests"] != nil || json["@context"] != nil {
            return try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        }
        throw C2PAVerifierError.invalidResponse("validate response did not contain crJSON")
    }

    // MARK: - Applied options

    /// Throws unless the server confirmed every option the request carried. A server
    /// that doesn't know an option drops it silently and validates with its own anchors
    /// at the current time, so a result without the confirmation is not the one asked for.
    private static func requireAppliedOptions(
        _ options: C2PAVerificationOptions?,
        confirmed: AppliedOptions?
    ) throws {
        guard let options else { return }
        var unconfirmed: [String] = []
        if options.trustAnchorsPEM != nil, confirmed?.trustAnchors != true {
            unconfirmed.append("trust_anchors")
        }
        if options.tsaTrustAnchorsPEM != nil, confirmed?.tsaTrustAnchors != true {
            unconfirmed.append("tsa_trust_anchors")
        }
        if let requested = options.validationTime {
            let requestedDate = parseRFC3339(requested)
            let appliedDate = confirmed?.validationTime.flatMap(parseRFC3339)
            let sameInstant = requestedDate.flatMap { requestedDate in
                appliedDate.map { abs($0.timeIntervalSince(requestedDate)) < 0.0005 }
            } ?? false
            if !sameInstant {
                unconfirmed.append("validation_time")
            }
        }
        if !unconfirmed.isEmpty {
            throw C2PAVerifierError.optionsNotApplied(unconfirmed)
        }
    }

    /// The server's `applied_options`: which request options it validated with.
    private struct AppliedOptions: Decodable {
        let trustAnchors: Bool?
        let tsaTrustAnchors: Bool?
        /// The validation time used, RFC 3339
        let validationTime: String?

        enum CodingKeys: String, CodingKey {
            case trustAnchors = "trust_anchors"
            case tsaTrustAnchors = "tsa_trust_anchors"
            case validationTime = "validation_time"
        }
    }

    /// The wrapped crJSON response, read only for its `applied_options`.
    private struct CRJSONEnvelope: Decodable {
        let appliedOptions: AppliedOptions?

        enum CodingKeys: String, CodingKey {
            case appliedOptions = "applied_options"
        }
    }

    // MARK: - Date helpers

    private static func parseDigits(_ chars: [Character], _ range: Range<Int>) -> Int? {
        var value = 0
        for i in range {
            guard let digit = chars[i].wholeNumberValue, chars[i].isASCII else { return nil }
            value = value * 10 + digit
        }
        return value
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default: return 0
        }
    }

    // MARK: - Wire payloads

    /// arkavo-rs `C2paValidateRequest`
    private struct ValidateRequest: Encodable {
        let manifest: String
        let contentHash: String?
        let exclusionRanges: [C2PAExclusionRange]?
        let collectionHashes: [C2PACollectionHashEntry]?
        let zipCentralDirectoryHash: String?
        let trustAnchors: String?
        let tsaTrustAnchors: String?
        let validationTime: String?
        let responseFormat: String?

        init(
            manifest: String,
            contentHash: String?,
            exclusionRanges: [C2PAExclusionRange]?,
            collectionHashes: [C2PACollectionHashEntry]?,
            zipCentralDirectoryHash: String? = nil,
            options: C2PAVerificationOptions?,
            responseFormat: String?
        ) {
            self.manifest = manifest
            self.contentHash = contentHash
            self.exclusionRanges = exclusionRanges
            self.collectionHashes = collectionHashes
            self.zipCentralDirectoryHash = zipCentralDirectoryHash
            self.trustAnchors = options?.trustAnchorsPEM
            self.tsaTrustAnchors = options?.tsaTrustAnchorsPEM
            self.validationTime = options?.validationTime
            self.responseFormat = responseFormat
        }

        enum CodingKeys: String, CodingKey {
            case manifest
            case contentHash = "content_hash"
            case exclusionRanges = "exclusion_ranges"
            case collectionHashes = "collection_hashes"
            case zipCentralDirectoryHash = "zip_central_directory_hash"
            case trustAnchors = "trust_anchors"
            case tsaTrustAnchors = "tsa_trust_anchors"
            case validationTime = "validation_time"
            case responseFormat = "response_format"
        }
    }

    /// arkavo-rs `C2paValidateResponse`
    private struct ValidateResponse: Decodable {
        let valid: Bool
        let errors: [String]?
        let creator: String?
        let provenanceChain: [Entry]?
        let aiGenerated: Bool?
        let digitalSourceType: String?
        let signedAt: String?
        let signer: SignerPayload?
        let signerSubject: String?
        let signerIssuer: String?
        let parentIngredient: ParentIngredientPayload?
        let timestampTrusted: Bool?
        let appliedOptions: AppliedOptions?

        struct Entry: Decodable {
            let action: String
            let actor: String
            let timestamp: String?
            let software: String?
        }

        struct SignerPayload: Decodable {
            let subject: String?
            let issuer: String?
        }

        struct ParentIngredientPayload: Decodable {
            let title: String?
            let validationStatus: String?
            let errors: [String]?
            let digitalSourceType: String?

            enum CodingKeys: String, CodingKey {
                case title
                case validationStatus = "validation_status"
                case errors
                case digitalSourceType = "digital_source_type"
            }
        }

        enum CodingKeys: String, CodingKey {
            case valid
            case errors
            case creator
            case provenanceChain = "provenance_chain"
            case aiGenerated = "ai_generated"
            case digitalSourceType = "digital_source_type"
            case signedAt = "signed_at"
            case signer
            case signerSubject = "signer_subject"
            case signerIssuer = "signer_issuer"
            case parentIngredient = "parent_ingredient"
            case timestampTrusted = "timestamp_trusted"
            case appliedOptions = "applied_options"
        }
    }

    private struct ErrorBody: Decodable {
        let error: String?
    }
}
