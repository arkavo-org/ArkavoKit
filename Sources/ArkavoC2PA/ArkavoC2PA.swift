// ArkavoC2PA - C2PA Content Provenance Integration
//
// This package provides C2PA (Coalition for Content Provenance and Authenticity)
// integration for ArkavoCreator and Arkavo clients, enabling cryptographic signing
// and verification of provenance chains.
//
// For verify-only consumers (such as `arkavo-ios`) that must not link any signing
// client or token-handling code, link the `ArkavoC2PAVerify` library product directly.
// `ArkavoC2PA` re-exports `ArkavoC2PAVerify` so existing `import ArkavoC2PA` callers
// continue working unchanged.
//
// ## Components
//
// - `ArkavoC2PAVerify` (re-exported here):
//   - `C2PAVerifier`: Local BMFF manifest detection (`hasManifest`), generalized BMFF
//     verification, caller-computed data-hash / collection-hash verification, and
//     `crJSON` conformance validation via `POST /c2pa/v1/validate`
//   - `C2PAVerification`, `C2PAProvenance`, `C2PAProvenanceAction`,
//     `C2PASignerIdentity`, `C2PAParentIngredient`, `C2PADigitalSourceType`,
//     `C2PAExclusionRange`, `C2PACollectionHashEntry`, `BMFFBox`, `C2PAManifestBox`
// - `ArkavoC2PA` (signing + full Creator integration):
//   - `C2PAServerSigner`: Signs MOV/MP4/M4A through the arkavo-rs signing server
//   - `C2PASigningService`: Client for the server's `POST /c2pa/v1/sign`
//   - `C2PAManifest` / `C2PAManifestBuilder`: Structured manifest metadata
//   - `C2PASigner` (deprecated): Legacy FFI wrapper for the retired `c2pa-opentdf-rs`
//
// ## Server signing
//
// ```swift
// let signer = C2PAServerSigner() // https://platform.arkavo.net
// let embedded = try await signer.sign(
//     inputFile: recordingURL,
//     outputFile: signedURL,
//     metadata: C2PASigningMetadata(title: "My Recording", creator: "creator@example.com")
// )
// ```
//
// Only a SHA-256 of the file leaves the device. The signed manifest goes in a
// C2PA box right after `ftyp`, and the chunk offsets in `moov` are moved to
// match. Check the result with `c2pa-verify` or `c2pa-sign` in this package.
//
// ## Verifying
//
// ```swift
// if try C2PAVerifier.hasManifest(recordingURL) { /* show the badge */ }
// switch try await C2PAVerifier().verify(recordingURL) {
// case .valid(let provenance): /* display provenance */
// case .invalid(let errors, _): /* handle verification failure */
// case .noManifest: /* unsigned */
// }
// ```
//
// `verify` sends only the manifest store and caller- or file-computed hashes; the
// endpoint needs no sign-in.

@_exported import ArkavoC2PAVerify
import Foundation
