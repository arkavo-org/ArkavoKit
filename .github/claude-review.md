<!-- Guidance for .github/workflows/claude-code-review.yml, read from the base branch. -->

# Review guidance: ArkavoKit

This Swift package is used by Creator, arkavo-ios and other apps, so its public API, stored data and
error cases are contracts.

- Sessions and registration: a stored token is removed only by the session that owns it, and a
  server that cannot be reached is not a rejection. A lost reply must be recoverable without a second
  account or an orphaned passkey.
- Catalogs: verify signatures, hashes and the policy binding before using the content.
- C2PA: a validation error must never be reported as valid, and signing failures must reach the
  caller.
- Capture and encoding: check actor isolation of callbacks, buffer lifetime, back-pressure and what
  happens when a recording stops early.
- Account identifiers, tokens and message content must not reach the console or logs.
- A public API or behavior change needs a matching version and a note for the apps that use it.
