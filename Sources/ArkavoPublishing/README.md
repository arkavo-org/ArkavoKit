# ArkavoPublishing

Protects a creator's recordings, publishes them and keeps the creator's catalog. Only an app that publishes links this
product: an app that reads catalogs needs `ArkavoCatalog` alone.

| Folder | What it does |
| --- | --- |
| `Protection` | The content check, the policy of a protected recording, and reading a protected archive |
| `Device` | The device token for a publish, from an App Attest key bound to the account |
| `Catalog` | Reads, merges, seals, signs and saves the creator's catalog, and decides who it is sealed for |
| `Publishing` | Pushes an archive to the publishing node over iroh, lists it, renames or removes it, and finishes a publish later |

The module has no user-facing text and no configuration of its own. Its errors are public cases, and what to tell a person is
the app's. What it keeps goes to the storage and the stores that the app gives it. One small table is the whole process's, in
memory alone: which published entries were linked to a recording since the app started, so that a read that is running doesn't
drop such a link.

## Adopting it

**What the app gives.** Everything comes in through initializers. `CatalogTagService`, `IrohPublisher` and
`DeviceTokenProvider` are the ones an app calls. `CatalogSigner`, `IdentityKeySet`, `OpenTDFCatalogKASClient` (for
`CatalogTDFSealer`) and `EveryoneAudienceDecision` are made for them, and each takes the URL or host of its own service and a
`PublishingTransport`. The app gives:

- the service URLs, and the transports: one for the publishing node, which `CatalogTagService` and `IrohPublisher` share; one of
  its own for `DeviceTokenProvider` (`DeviceTokenProvider.makeSession()`); and for `OpenTDFCatalogKASClient` and
  `EveryoneAudienceDecision` one that keeps no cookies (`OpenTDFCatalogKASClient.makeSession()`);
- the stored session token, read at each use, and the passkey prompt of `CatalogSigner`;
- its own iroh node, asked for once a publish needs it (`PublishingNode`);
- storage for what is kept on the device (`PublishingStorage`, `DeviceKeyStore`, `CatalogManifestStore`), under keys the app
  names;
- its own check before an upload (`UploadApproving`). There is no default: an app without one says so with a type that
  approves;
- how it marks a recording's content (`ContentMarkingScheme.shipped`).

**Protecting.** Run `SafetyFilter` on the file that is protected, and give the result's `videoDigest` to the protection, which
is what binds the two together. `SafetyFilter.classify` takes the creator's answers first. `SafetyFilter.analyze` and
`SafetyFilter.finalize` show the creator what was found before they answer: `SafetyTagging.overruled` says whether the
answers leave out a type that was found, or something found without a type while nothing is tagged. Any tag stands for
something without a type.

The policy of `TDFPolicyBuilder` is for ArkavoMediaKit's FairPlay packaging, which adds the `arkavo:` members of a protected
recording to it. Only the packaging makes a recording that can be published: an archive whose policy has no `arkavo:` member
isn't published or listed (`.recordingNotPackaged`), and `CatalogTDFSealer` seals catalog documents only.

**Reading an archive.** `ProtectedArchiveReader` goes by the archive's directory: a file whose own header names it differently
has the name that the directory gives it.

**Publishing.** `IrohPublisher.publish` does all of it, and asks for the passkey before the upload.

- Keep the `UnlistedPublication` that `onUploaded` gives until the publish returns. After a failure or a relaunch
  `IrohPublisher.list(_:requiredStoredAudience:requiredNewAudience:phase:)` finishes it with no other upload.
- A `CatalogCommitFailure` with any error but `.ingestUnconfirmed` means that the archive was uploaded and isn't listed. It has
  the same value, the signed update when that can still be sent, and with `.notApproved` what the app's own check threw.
- With `.ingestUnconfirmed` the node hadn't confirmed the pushed archive within `ingestTimeout`, 20 minutes unless the app gives
  another, and may not hold it yet. That is no refusal. The retry is `list` with the failure's `unlisted`, some time later: it
  asks the node first. Don't commit the kept update until the node holds the archive, and don't upload it again meanwhile.
  `list` says `.payloadNotIngested` as long as the node doesn't hold it: try `list` again later.
- `IrohPublishError(catalogError:publication:)` reads every failure of a publish, a rename, a removal or a catalog read as one type.
  Handle a `CancellationError`, and what the app's own node or check threw, before it.
- After `.outcomeUnknown` read the catalog: the update may have been saved.

**Another title.** `IrohPublisher.rename(contentID:title:for:phase:)` changes the title of a listed recording in one signed
update: no upload, no new protection, and the entry never leaves the catalog. `RecordingTitle` is what a title may hold, and
`RecordingTitle.fieldText(_:)` what a text field keeps of what is typed. The device needs the recording's manifest, as for any
update that lists it: `.missingManifest` says that it has none. The call returns false when nothing was changed, because the
catalog doesn't list the recording any more or has that title already. The app's `UploadApproving` isn't asked.

**What else the catalog says.** Every update keeps the creator's profile and what this version doesn't know of the catalog.
Only `setProfile` changes the profile, and only `clearCatalog` and `removeAll` empty it with everything else.

**The account.** `list`, `uploadAgain`, `rename` and `remove` of `IrohPublisher`, and `prepare`, `rename`, `remove`,
`removeAll` and `hasCatalog` of `CatalogTagService`, take the account they are for. Give the one the action was begun for. With
another one signed in nothing is read, signed or sent.

**What this device published.** `IrohPublisher.liveCatalog(onPointer:)` reads the catalog and brings what the device keeps of
the account's publishes up to it: what another device removed is no longer published from here, and a kept
`UnlistedPublication` of it isn't listed again. So show a creator their catalog with this one, and read it when they come back
to it. There is nothing else to call. `CatalogTagService.readLiveCatalog(onPointer:)` gives the same catalog and leaves what
the device keeps as it is.

**The stored catalog.** Each answer has a way on of its own:

| Error | What to do |
| --- | --- |
| `.catalogUnreadable`, or `.catalogUnopenable` from an update | Try again later. It can also be for good, see below |
| `.entryUnopenable`, from a rename | The catalog is fine: only this recording's title can't be changed here, see below |
| `.catalogNeedsNewerApp` | Ask for an update of the app: a newer one wrote the catalog |
| `.storedCatalogRefused` | Tell the creator why, and with their word call `IrohPublisher.acceptStoredCatalog(_:unverified:outdated:)` |
| `.storedCatalogOutOfReach` | Another try doesn't help. This device goes on once the catalog verifies or another device saves it |

A catalog can be one that never opens, the current one as well as an older one. Each read of the current one is
`.catalogUnreadable` then. An older one is opened before it is accepted, so accepting it is `.catalogUnreadable` too, and the
next read refuses it again: don't ask for the creator's word again. When the error stays, tell the creator so: this device goes
on once the catalog opens, or another device that can open it saves one. With `.catalogNeedsNewerApp` an update of the app opens
it. Until then nothing here changes the catalog. `IrohPublisher.clearCatalog(of:)` and
`CatalogTagService.removeAll(for:phase:)` can't empty it either: they throw `.catalogNeedsNewerApp` for a newer app's catalog,
and `.catalogUnopenable` for any other that doesn't open.

`.entryUnopenable` isn't about the catalog. What one entry says of its recording doesn't open, belongs to another entry, or
has something that this version doesn't read, and a rename writes nothing that it couldn't read whole. An update of the app can
help. The other entries can still be renamed, and this one can be removed.

**The device token.** Give `DeviceTokenProvider.token(for:minimumFreshness:)` to both `IrohPublisher` and
`CatalogTagService`. It never fails a publish. It hands on only a token that names the account it was minted for: a service
token without an account id is dropped, and the publish goes on without a device token. `.deviceNotVerified` says that the
publish needed one.

**Deleting an account.** `IrohPublisher.clearCatalog(of:)` empties the catalog of an account that is deleted next, and only of
one. `CatalogTagService.removeAll(for:phase:)` empties the catalog of an account that stays. `clearCatalog` throws
`CatalogSessionUnknown` when it can't tell whose session is stored. That doesn't say that the account has nothing to empty, so
let the creator try again before the account goes. `IrohPublishError(catalogError:publication:)` reads it as
`.serviceUnreachable`; look for it first to tell the two apart.
