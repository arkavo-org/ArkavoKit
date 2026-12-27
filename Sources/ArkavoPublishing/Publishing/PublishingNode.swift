import Foundation
import IrohSwift

/// Where the publishing node listens, from `GET /node`.
public struct IrohNodeAddress: Decodable, Equatable, Sendable {
    /// 64 lowercase hex characters.
    public let endpointId: String
    public let relayUrl: String?
    public let directAddresses: [String]
    /// The largest archive the node ingests; absent from nodes that don't report it.
    public var maxBlobBytes: Int64?

    public init(endpointId: String, relayUrl: String?, directAddresses: [String], maxBlobBytes: Int64? = nil) {
        self.endpointId = endpointId
        self.relayUrl = relayUrl
        self.directAddresses = directAddresses
        self.maxBlobBytes = maxBlobBytes
    }
}

/// The local iroh node, as publishing uses it.
public protocol PublishingNode: Sendable {
    /// The endpoint ID: 64 lowercase hex characters.
    func endpointID() async throws -> String
    /// An Ed25519 signature with the endpoint key.
    func sign(_ message: Data) async throws -> Data
    /// Pushes a file to the remote node; returns its BLAKE3 hash in lowercase hex. A cancelled task ends the push with
    /// `CancellationError`.
    func push(fileURL: URL, to address: IrohNodeAddress) async throws -> String
}

/// Who the node says owns a recording: the `owner` of `GET /publish/recordings/<hash>`. It never names the
/// other account.
enum RecordingOwner: String, Decodable, Sendable {
    case you
    case anotherAccount = "another account"
    /// No account owns it: the next push claims it.
    case nobody = "none"
}

/// The app's iroh node as a `PublishingNode`.
public struct IrohNodePublishing: PublishingNode {
    let node: IrohNode

    public init(node: IrohNode) {
        self.node = node
    }

    public func endpointID() async throws -> String {
        try await node.endpointID()
    }

    public func sign(_ message: Data) async throws -> Data {
        try await node.sign(message)
    }

    public func push(fileURL: URL, to address: IrohNodeAddress) async throws -> String {
        try await node.pushToNode(nodeId: address.endpointId, relayUrl: address.relayUrl,
                                  directAddrs: address.directAddresses, fileURL: fileURL)
    }
}
