import ArkavoC2PAVerify
import Darwin
import Foundation

/// C2PA Verify CLI — drives `C2PAVerifier`'s real validation path to emit
/// C2PA Conformance Program v0.2 `crJSON` output (never shells out to `c2patool`).
///
/// Usage:
///   c2pa-verify <asset> [--trust-anchors PEM] [--tsa-anchors PEM]
///               [--validation-time RFC3339] [--server URL] [--out PATH]
@main
struct C2PAVerifyCLI {
    static func main() async {
        setbuf(stdout, nil)
        setbuf(stderr, nil)

        let result = await run(arguments: Array(CommandLine.arguments.dropFirst()))
        if !result.stdout.isEmpty {
            FileHandle.standardOutput.write(result.stdout)
        }
        if !result.stderr.isEmpty {
            fputs(result.stderr, stderr)
        }
        exit(result.exitCode)
    }

    struct CLIResult: Equatable, Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: String
    }

    static let usageText = """
    C2PA Verify CLI — validates an asset through C2PAVerifier and writes crJSON

    Usage:
      c2pa-verify <asset> [options]

    Options:
      --trust-anchors PEM     Path to C2PA Trust List PEM file
      --tsa-anchors PEM       Path to TSA Trust List PEM file
      --validation-time TIME  Validation time in RFC 3339 format (e.g. 2026-10-25T17:30:00Z)
      --server URL            Validation server URL (default: \(C2PAVerifier.defaultServerURL))
      --out PATH              Write crJSON output to PATH instead of stdout
      -h, --help              Show this help message
    """

    static func run(
        arguments: [String],
        session: URLSession? = nil,
        transport: C2PAVerifier.Transport? = nil
    ) async -> CLIResult {
        if arguments.contains("--help") || arguments.contains("-h") {
            return CLIResult(exitCode: 0, stdout: Data((usageText + "\n").utf8), stderr: "")
        }

        let options: C2PAVerifyOptions
        do {
            options = try C2PAVerifyOptions(arguments: arguments)
        } catch let error as C2PAVerifyOptions.ParseError {
            return CLIResult(
                exitCode: 2,
                stdout: Data(),
                stderr: "Error: \(error.localizedDescription)\n\n\(usageText)\n"
            )
        } catch {
            return CLIResult(exitCode: 2, stdout: Data(), stderr: "Error: \(error.localizedDescription)\n")
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: options.asset.path, isDirectory: &isDir),
              !isDir.boolValue
        else {
            return CLIResult(
                exitCode: 2,
                stdout: Data(),
                stderr: "Error: asset file not found: \(options.asset.path)\n"
            )
        }

        let trustPEM: String?
        let tsaPEM: String?
        do {
            trustPEM = try options.trustAnchors.map { try String(contentsOf: $0, encoding: .utf8) }
            tsaPEM = try options.tsaAnchors.map { try String(contentsOf: $0, encoding: .utf8) }
        } catch {
            return CLIResult(
                exitCode: 2,
                stdout: Data(),
                stderr: "Error: failed to read trust anchors PEM: \(error.localizedDescription)\n"
            )
        }

        if let outURL = options.out {
            var outIsDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: outURL.path, isDirectory: &outIsDir), outIsDir.boolValue {
                return CLIResult(
                    exitCode: 2,
                    stdout: Data(),
                    stderr: "Error: output path is a directory: \(outURL.path)\n"
                )
            }
        }

        let verifier: C2PAVerifier
        if let transport {
            verifier = C2PAVerifier(serverURL: options.serverURL, transport: transport)
        } else if let session {
            verifier = C2PAVerifier(serverURL: options.serverURL, session: session)
        } else {
            verifier = C2PAVerifier(serverURL: options.serverURL)
        }

        let verificationOptions = C2PAVerificationOptions(
            trustAnchorsPEM: trustPEM,
            tsaTrustAnchorsPEM: tsaPEM,
            validationTime: options.validationTime
        )

        do {
            var crjson = try await verifier.verifyCRJSON(options.asset, options: verificationOptions)
            if crjson.last != 0x0A {
                crjson.append(0x0A)
            }
            if let outURL = options.out {
                try crjson.write(to: outURL, options: .atomic)
                return CLIResult(exitCode: 0, stdout: Data(), stderr: "")
            }
            return CLIResult(exitCode: 0, stdout: crjson, stderr: "")
        } catch {
            return CLIResult(
                exitCode: 1,
                stdout: Data(),
                stderr: "Error: \(error.localizedDescription)\n"
            )
        }
    }
}

struct C2PAVerifyOptions: Equatable, Sendable {
    enum ParseError: Error, LocalizedError, Equatable {
        case missingAsset
        case unexpectedArgument(String)
        case missingValue(String)
        case invalidServerURL(String)
        case invalidValidationTime(String)

        var errorDescription: String? {
            switch self {
            case .missingAsset:
                return "missing required <asset> path"
            case .unexpectedArgument(let arg):
                return "unexpected argument: \(arg)"
            case .missingValue(let flag):
                return "missing value for \(flag)"
            case .invalidServerURL(let value):
                return "invalid --server URL: \(value)"
            case .invalidValidationTime(let value):
                return "invalid --validation-time (expected RFC 3339): \(value)"
            }
        }
    }

    let asset: URL
    let trustAnchors: URL?
    let tsaAnchors: URL?
    let validationTime: String?
    let serverURL: URL
    let out: URL?

    init(arguments: [String]) throws {
        var positional: [String] = []
        var trustAnchors: URL?
        var tsaAnchors: URL?
        var validationTime: String?
        var serverURL = C2PAVerifier.defaultServerURL
        var out: URL?

        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--trust-anchors":
                guard let value = iterator.next(), !value.isEmpty else {
                    throw ParseError.missingValue("--trust-anchors")
                }
                trustAnchors = URL(fileURLWithPath: value)
            case "--tsa-anchors":
                guard let value = iterator.next(), !value.isEmpty else {
                    throw ParseError.missingValue("--tsa-anchors")
                }
                tsaAnchors = URL(fileURLWithPath: value)
            case "--validation-time":
                guard let value = iterator.next(), !value.isEmpty else {
                    throw ParseError.missingValue("--validation-time")
                }
                guard C2PAVerifier.isValidRFC3339(value) else {
                    throw ParseError.invalidValidationTime(value)
                }
                validationTime = value
            case "--server":
                guard let value = iterator.next(), !value.isEmpty else {
                    throw ParseError.missingValue("--server")
                }
                guard let url = URL(string: value),
                      let scheme = url.scheme?.lowercased(),
                      (scheme == "https" || scheme == "http"),
                      let host = url.host, !host.isEmpty
                else {
                    throw ParseError.invalidServerURL(value)
                }
                serverURL = url
            case "--out":
                guard let value = iterator.next(), !value.isEmpty else {
                    throw ParseError.missingValue("--out")
                }
                out = URL(fileURLWithPath: value)
            default:
                if argument.hasPrefix("-") {
                    throw ParseError.unexpectedArgument(argument)
                }
                positional.append(argument)
            }
        }

        guard let assetPath = positional.first else {
            throw ParseError.missingAsset
        }
        guard positional.count == 1 else {
            throw ParseError.unexpectedArgument(positional[1])
        }

        self.asset = URL(fileURLWithPath: assetPath)
        self.trustAnchors = trustAnchors
        self.tsaAnchors = tsaAnchors
        self.validationTime = validationTime
        self.serverURL = serverURL
        self.out = out
    }
}
