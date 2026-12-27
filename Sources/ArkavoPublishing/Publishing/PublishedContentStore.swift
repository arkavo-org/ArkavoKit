import Foundation
import Synchronization

/// The contentIDs each account published from this device, with their payload hashes, under one storage key as
/// `[sub: [contentID: payloadHash]]`. Scoped by `sub` because the catalog a record stands for is that account's:
/// another account signed in on this device must not be offered its removal.
///
/// Beside them, under a second key as `[sub: [contentID: file-name id]]`, the recording file each contentID was
/// published from: a Policy ID doesn't name its file, and a file protected again has another one, so the link is how a
/// later publish finds the entry of the recording's earlier archive. A link is forgotten whenever its record is.
///
/// Under a third key, as `[sub: [payloadHash: note]]`, what became of each archive this device uploaded (`Archive`). It is
/// what a listing that is finished later is judged by, so it outlives the record: an archive that was replaced or removed
/// since its upload stays noted as that.
public struct PublishedContentStore: Sendable {
    let storage: any PublishingStorage
    let key: String
    let linksKey: String
    let archivesKey: String

    /// Every change is a read and a write of a whole table, so changes take turns. Recursive, because an app that observes
    /// its own storage may read from here while a change is being written.
    private static let changes = NSRecursiveLock()

    /// Another mark with each link made since the app started, by the links' key, the account and the contentID, so a read
    /// tells a link that was made again from one that was there (`reconcile`). A link has no archive to be noted with.
    private static let linkMarks = Mutex<[[String]: UUID]>([:])

    private func linkMarks(sub: String) -> [String: UUID] {
        Self.linkMarks.withLock { marks in
            Dictionary(uniqueKeysWithValues: marks.filter { $0.key[0] == linksKey && $0.key[1] == sub }.map { ($0.key[2], $0.value) })
        }
    }

    public init(storage: any PublishingStorage, key: String, linksKey: String, archivesKey: String) {
        self.storage = storage
        self.key = key
        self.linksKey = linksKey
        self.archivesKey = archivesKey
    }

    /// Values that aren't a `[contentID: payloadHash]` dictionary are ignored.
    private var records: [String: [String: String]] { table(key) }

    /// Values that aren't a `[contentID: file-name id]` dictionary are ignored.
    private var allLinks: [String: [String: String]] { table(linksKey) }

    private func table<Value>(_ key: String, of _: Value.Type = String.self) -> [String: [String: Value]] {
        storage.dictionary(forKey: key).compactMapValues { $0 as? [String: Value] }
    }

    /// Writes `table` back with `change` applied to the account's part, and drops the account once it has none left.
    private func update<Value: Equatable>(_ key: String, sub: String, _ change: (inout [String: Value]) -> Void) {
        Self.changes.withLock {
            var all = table(key, of: Value.self)
            var mine = all[sub] ?? [:]
            let before = mine
            change(&mine)
            guard mine != before else { return }
            all[sub] = mine.isEmpty ? nil : mine
            storage.setObject(all, forKey: key)
        }
    }

    private func updateText(_ key: String, sub: String, _ change: (inout [String: String]) -> Void) {
        update(key, sub: sub, change)
    }

    /// The account's links: the file-name id (`CatalogContentID.fileKey(forRecordingFileName:)`) of the recording file
    /// each contentID was published from.
    public func links(sub: String) -> [String: String] {
        allLinks[sub] ?? [:]
    }

    /// Links a listed contentID to its recording's file, with no record: for an entry this device didn't publish,
    /// before a re-protect gives the file another Policy ID.
    public func link(sub: String, contentID: String, fileKey: String) {
        Self.changes.withLock {
            updateText(linksKey, sub: sub) { $0[contentID] = fileKey }
            Self.linkMarks.withLock { $0[[linksKey, sub, contentID]] = UUID() }
        }
    }

    public func isPublished(sub: String, contentID: String) -> Bool {
        records[sub]?[contentID] != nil
    }

    /// Every contentID the account published from this device.
    public func contentIDs(sub: String) -> Set<String> {
        records[sub].map { Set($0.keys) } ?? []
    }

    /// Records a published contentID, and with `fileKey` its link to the recording's file. Its archive is noted as listed.
    public func record(sub: String, contentID: String, payloadHash: String, fileKey: String? = nil) {
        Self.changes.withLock {
            updateText(key, sub: sub) { $0[contentID] = payloadHash }
            if let fileKey { link(sub: sub, contentID: contentID, fileKey: fileKey) }
            updateArchives(sub: sub) { archives in
                archives[payloadHash] = Archive(state: .listed, contentID: contentID,
                                                fileKey: fileKey ?? archives[payloadHash]?.fileKey, change: UUID())
            }
        }
    }

    /// Forgets the record of a contentID, and its link: the creator removed it. What was uploaded of the same recording and
    /// isn't listed yet is noted as removed with it, so finishing it later doesn't list the recording again.
    public func forget(sub: String, contentID: String) {
        Self.changes.withLock {
            let fileKey = links(sub: sub)[contentID]
            updateArchives(sub: sub) { archives in
                for (hash, archive) in archives where archive.state != .superseded {
                    if archive.contentID == contentID || (fileKey != nil && archive.fileKey == fileKey) {
                        archives[hash]?.state = .removed
                        archives[hash]?.change = UUID()
                    }
                }
            }
            drop(sub: sub, contentID: contentID)
        }
    }

    /// Forgets the record and the link of an entry that another archive of the same recording replaced.
    func replace(sub: String, contentID: String) {
        drop(sub: sub, contentID: contentID)
        updateArchives(sub: sub) { archives in
            for (hash, archive) in archives where archive.contentID == contentID && archive.state != .removed {
                archives[hash]?.state = .superseded
            }
        }
    }

    private func drop(sub: String, contentID: String) {
        for key in [key, linksKey] {
            updateText(key, sub: sub) { $0.removeValue(forKey: contentID) }
        }
    }

    /// Forgets everything the account published from this device, links included: its catalog was emptied. Each archive it
    /// uploaded stays noted as removed; `erase(sub:)` forgets that too.
    public func forgetAll(sub: String) {
        for key in [key, linksKey] {
            updateText(key, sub: sub) { $0.removeAll() }
        }
        updateArchives(sub: sub) { archives in
            for hash in archives.keys {
                archives[hash]?.state = .removed
                archives[hash]?.change = UUID()
            }
        }
    }

    /// Forgets the account: for one that was deleted, and can finish nothing any more.
    public func erase(sub: String) {
        for key in [key, linksKey] {
            updateText(key, sub: sub) { $0.removeAll() }
        }
        updateArchives(sub: sub) { $0.removeAll() }
    }

    /// What is kept of every account at one moment.
    struct Snapshot: Sendable {
        fileprivate let records: [String: [String: String]]
        fileprivate let links: [String: [String: String]]
        fileprivate let archives: [String: [String: [String: String]]]
        fileprivate let linkMarks: [[String]: UUID]
    }

    func snapshot() -> Snapshot {
        Self.changes.withLock {
            Snapshot(records: records, links: allLinks, archives: table(archivesKey, of: [String: String].self),
                     linkMarks: Self.linkMarks.withLock { $0 })
        }
    }

    /// Forgets the account's records, and its links, whose contentID the live catalog doesn't list: an
    /// entry removed from another device. Other accounts' are left alone. The archives are noted as the catalog has them.
    ///
    /// What the creator gave up with a newer catalog wasn't removed, and neither was its recording: it stays noted as
    /// uploaded.
    /// - Parameter snapshot: What was kept before the catalog was asked for. A publish or a removal can end while the
    ///   answer is on its way, so the answer says nothing about what changed since. That is told by the archive's note, not
    ///   by the record alone: one that is published again gets the record and the link it had.
    func reconcile(sub: String, listed: Set<String>, since snapshot: Snapshot) {
        Self.changes.withLock {
            let links = links(sub: sub)
            let (earlierLinks, earlierRecords) = (snapshot.links[sub] ?? [:], snapshot.records[sub] ?? [:])
            let earlierArchives = snapshot.archives[sub] ?? [:]
            let republished = contentIDs(sub: sub, writtenSince: snapshot)
            let isGone = { (link: (key: String, value: String)) in
                !listed.contains(link.key) && !republished.contains(link.key) && earlierLinks[link.key] == link.value
            }
            let gone = Set(links.filter(isGone).values).subtracting(links.filter { !isGone($0) }.values)
            updateText(key, sub: sub) { mine in
                mine = mine.filter {
                    listed.contains($0.key) || republished.contains($0.key) || earlierRecords[$0.key] != $0.value
                }
            }
            updateText(linksKey, sub: sub) { mine in mine = mine.filter { !isGone($0) } }
            updateArchives(sub: sub) { archives in
                for (hash, archive) in archives
                where archive.state != .superseded && archive.stored == earlierArchives[hash] {
                    if listed.contains(archive.contentID) {
                        archives[hash]?.state = .listed
                    } else if archive.state == .givenUp {
                        archives[hash]?.state = .uploaded
                    } else if archive.state == .listed || archive.fileKey.map(gone.contains) == true {
                        archives[hash]?.state = .removed
                    }
                }
            }
        }
    }

    /// The contentIDs that were published or linked from this device since `snapshot`, as they were or not.
    private func contentIDs(sub: String, writtenSince snapshot: Snapshot) -> Set<String> {
        let (archives, earlier) = (archives(sub: sub), snapshot.archives[sub] ?? [:])
        let published = (records[sub] ?? [:]).filter { _, hash in
            archives[hash]?.change != earlier[hash].flatMap(Archive.init(stored:))?.change
        }.keys
        let linked = linkMarks(sub: sub).filter { $0.value != snapshot.linkMarks[[linksKey, sub, $0.key]] }.keys
        return Set(published).union(linked)
    }

    /// The first of two steps by which the creator goes on from a stored catalog that is older than one this device knows of,
    /// or from none: notes what becomes of each archive once `answer` is accepted, and changes nothing yet. What that catalog
    /// lists is listed. Nothing else this device listed has to be in it, so such an archive was uploaded and never removed: it
    /// can be listed again as it is. The same for one that waits to be listed, whose recording's earlier archive may be
    /// missing there.
    ///
    /// The app can end between the two steps. The note says which answer it is for, so `settle(isAccepted:)` tells later
    /// whether that one was accepted.
    func note(sub: String, listed: Set<String>, onceAccepted answer: String) {
        updateArchives(sub: sub) { archives in
            for (hash, archive) in archives where archive.state != .superseded {
                if listed.contains(archive.contentID) {
                    archives[hash]?.next = .init(state: .listed, answer: answer)
                } else if archive.state == .listed || archive.state == .uploaded {
                    archives[hash]?.next = .init(state: .givenUp, answer: answer)
                } else {
                    archives[hash]?.next = nil
                }
            }
        }
    }

    /// The second step, for every account: what was noted for an answer that is accepted now holds. What was noted for
    /// another one waits, since that one can be about to be accepted.
    func settle(isAccepted: (_ sub: String, _ answer: String) -> Bool) {
        for sub in table(archivesKey, of: [String: String].self).keys {
            updateArchives(sub: sub) { archives in
                for (hash, archive) in archives {
                    guard let next = archive.next, isAccepted(sub, next.answer) else { continue }
                    archives[hash]?.state = next.state
                }
            }
        }
    }

    /// Every contentID this device listed or uploaded a recording's file under: the linked ones, and those of its earlier
    /// archives, which an older catalog can still list.
    func contentIDs(sub: String, ofFile fileKey: String) -> Set<String> {
        CatalogContentID.recorded(forFileKey: fileKey, in: links(sub: sub))
            .union(archives(sub: sub).values.filter { $0.fileKey == fileKey }.map(\.contentID))
    }

    // MARK: - The archives

    /// What this device knows of an archive it uploaded.
    struct Archive: Equatable, Sendable {
        enum State: String {
            /// The node has it, and no catalog this device saved lists it.
            case uploaded
            /// This device saved, or read, a catalog that lists it.
            case listed
            /// It was listed or uploaded, and the creator goes on from an older catalog since, or from none. It can be listed
            /// as one that was uploaded can.
            case givenUp
            /// A later archive of the same recording was uploaded.
            case superseded
            /// The recording was removed since.
            case removed
        }

        /// What it becomes once the creator goes on from an answer of the node.
        struct Next: Equatable, Sendable {
            let state: State
            /// `StoredCatalogRefusal.answer`.
            let answer: String
        }

        /// A new state is about what happened since, so nothing noted before it counts any more.
        var state: State {
            didSet { next = nil }
        }
        var next: Next?
        /// The contentID it is, or would be, listed under.
        var contentID: String
        /// The recording file's file-name id; nil when it isn't known.
        var fileKey: String?
        /// Another one with each upload, listing and removal from this device, so one that ends as it was is still told from
        /// none. What a read catalog or its acceptance says of the archive leaves it as it is. Nil in an earlier note.
        var change: UUID?

        init(state: State, contentID: String, fileKey: String?, change: UUID? = nil) {
            self.state = state
            self.contentID = contentID
            self.fileKey = fileKey
            self.change = change
        }

        init?(stored: [String: String]) {
            guard let state = stored["state"].flatMap(State.init), let contentID = stored["contentID"] else { return nil }
            self.init(state: state, contentID: contentID, fileKey: stored["file"],
                      change: stored["change"].flatMap(UUID.init(uuidString:)))
            if let next = stored["next"].flatMap(State.init), let answer = stored["answer"] {
                self.next = Next(state: next, answer: answer)
            }
        }

        var stored: [String: String] {
            var stored = ["state": state.rawValue, "contentID": contentID]
            stored["file"] = fileKey
            stored["next"] = next?.state.rawValue
            stored["answer"] = next?.answer
            stored["change"] = change?.uuidString
            return stored
        }
    }

    func archives(sub: String) -> [String: Archive] {
        (table(archivesKey, of: [String: String].self)[sub] ?? [:]).compactMapValues(Archive.init(stored:))
    }

    private func updateArchives(sub: String, _ change: (inout [String: Archive]) -> Void) {
        update(archivesKey, sub: sub) { (mine: inout [String: [String: String]]) in
            var archives = mine.compactMapValues(Archive.init(stored:))
            change(&archives)
            mine = archives.mapValues(\.stored)
        }
    }

    /// Notes that the node has an archive this account publishes. It is the recording's newest one from then on. What was
    /// given up of the recording says nothing about this one either.
    /// - Parameter base: The contentIDs of the catalog the archive is to be listed in, and what was kept before that was
    ///   read. A record or a link of the recording's that it doesn't list is of an entry that was removed before this upload,
    ///   so it goes: a later read would take it for a removal that came after.
    func noteUpload(sub: String, payloadHash: String, contentID: String, fileKey: String?,
                    base: (listed: Set<String>, since: Snapshot)? = nil) {
        Self.changes.withLock {
            if let base {
                let earlier = fileKey.map { contentIDs(sub: sub, ofFile: $0) } ?? []
                for gone in earlier.union([contentID]).subtracting(base.listed)
                    .subtracting(contentIDs(sub: sub, writtenSince: base.since)) {
                    drop(sub: sub, contentID: gone)
                }
            }
            noteNewest(sub: sub, payloadHash: payloadHash, contentID: contentID, fileKey: fileKey)
        }
    }

    private func noteNewest(sub: String, payloadHash: String, contentID: String, fileKey: String?) {
        updateArchives(sub: sub) { archives in
            var state = Archive.State.uploaded
            if let fileKey {
                for (hash, archive) in archives where archive.fileKey == fileKey && archive.state != .removed {
                    if archive.state == .givenUp { state = .givenUp }
                    archives[hash]?.state = .superseded
                }
            }
            archives[payloadHash] = Archive(state: state, contentID: contentID, fileKey: fileKey, change: UUID())
        }
    }
}
