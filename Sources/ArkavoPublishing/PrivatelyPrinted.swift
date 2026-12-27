import Foundation

/// A value that says what it is when it is printed, and never what it holds. An app logs an error, a value it keeps or a
/// service by interpolating it, and a crash report or a debugger walks into it: a title, an account, a token, a policy or
/// a file's place would end up in a log that way. So `"\(value)"`, `String(reflecting:)` and `dump` all give the one line
/// here, and whoever needs a field reads it by its name.
public protocol PrivatelyPrinted: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension PrivatelyPrinted {
    /// The type's name.
    public var description: String { "\(Self.self)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: EmptyCollection<Mirror.Child>()) }
}

// MARK: - Errors: the case, with what tells it apart

extension IrohPublishError: PrivatelyPrinted {}
extension CatalogTagError: PrivatelyPrinted {}
extension StoredCatalogRefusal: PrivatelyPrinted {}

extension CatalogCommitFailure: PrivatelyPrinted {
    public var description: String { "CatalogCommitFailure(\(error))" }
}

extension FairPlayArchive.LayoutError: PrivatelyPrinted {
    /// Without the entry's name, which is the archive's own word.
    public var description: String {
        switch self {
        case .missingEntry: "missingEntry"
        case .unexpectedEntry: "unexpectedEntry"
        }
    }
}

// MARK: - Choices: the case alone

extension CatalogAudience: PrivatelyPrinted {
    public var description: String { "\(kind)" }
}

extension StoredCatalogAudience: PrivatelyPrinted {
    public var description: String { "\(kind)" }
}

extension PatreonCampaignState: PrivatelyPrinted {
    public var description: String {
        switch self {
        case .campaign: "campaign"
        case .noCampaign: "noCampaign"
        case .unknown: "unknown"
        }
    }
}

extension StoredSession: PrivatelyPrinted {
    public var description: String {
        switch self {
        case .value: "value"
        case .none: "none"
        case .unreadable: "unreadable"
        }
    }
}

extension CatalogChange: PrivatelyPrinted {
    public var description: String {
        switch self {
        case .list: "list"
        case .rename: "rename"
        case .remove: "remove"
        case .removeAll: "removeAll"
        case .setProfile: "setProfile"
        }
    }
}

extension CatalogPublishGate.Change: PrivatelyPrinted {
    public var description: String {
        switch self {
        case .publish: "publish"
        case .hide: "hide"
        case .removeAll: "removeAll"
        }
    }
}

extension SafetyFilterOutcome: PrivatelyPrinted {
    /// Without what the analysis found and the creator said. `recordLine(recordingID:)` has it, for a record on the device.
    public var description: String {
        switch self {
        case .passed: "passed"
        case .tagged: "tagged"
        case .refused(let error): "refused(\(error))"
        }
    }
}

// MARK: - Values: the type alone

// Of a recording or a catalog.
extension UnlistedPublication: PrivatelyPrinted {}
extension CatalogPublication: PrivatelyPrinted {}
extension RecordingTitle: PrivatelyPrinted {}
extension CatalogListingResult: PrivatelyPrinted {}
extension PublishedEntry: PrivatelyPrinted {}
extension PreparedCatalogUpdate: PrivatelyPrinted {}
extension CatalogDisplayEntry: PrivatelyPrinted {}
extension LiveCatalog: PrivatelyPrinted {}
extension CatalogManifestRequest: PrivatelyPrinted {}
extension RecordingManifest: PrivatelyPrinted {}
extension RecordingPolicy: PrivatelyPrinted {}
extension CatalogTDFPolicy: PrivatelyPrinted {}
extension FairPlayArchive: PrivatelyPrinted {}

// What a recording shows, by the creator's word or the analysis's.
extension ContentDeclaration: PrivatelyPrinted {}
extension SensitiveContentFindings: PrivatelyPrinted {}
extension SafetyAnalysis: PrivatelyPrinted {}
extension SafetyClassification: PrivatelyPrinted {}
extension SafetyTagging: PrivatelyPrinted {}
extension ContentMarking: PrivatelyPrinted {}

// Of an account, a device or a request.
extension CatalogAssertion: PrivatelyPrinted {}
extension DeviceTokenClaims: PrivatelyPrinted {}
extension IrohNodeAddress: PrivatelyPrinted {}
extension PublishingTransport.Answer: PrivatelyPrinted {}

// MARK: - Services and stores, which hold some of the above

extension IrohPublisher: PrivatelyPrinted {}
extension CatalogTagService: PrivatelyPrinted {}
extension CatalogSigner: PrivatelyPrinted {}
extension DeviceTokenProvider: PrivatelyPrinted {}
extension DeviceKeyStore: PrivatelyPrinted {}
extension CatalogSeqStore: PrivatelyPrinted {}
extension PublishedContentStore: PrivatelyPrinted {}
extension CatalogAudienceChoice: PrivatelyPrinted {}
extension EveryoneAudiencePermission: PrivatelyPrinted {}
extension EveryoneAudienceDecision: PrivatelyPrinted {}
extension CatalogManifestDirectory: PrivatelyPrinted {}
extension UserDefaultsStorage: PrivatelyPrinted {}
extension IrohNodePublishing: PrivatelyPrinted {}
