import Foundation

/// Whether an account may publish its catalog for everyone signed in to Arkavo. Which accounts may is the platform's
/// policy, and the app names none. It is asked only through `CatalogAudienceChoice`, and only while that is enabled.
///
/// What is kept, per account, for the app session: a permit, and a denial unless the creator has a stored choice, since
/// a denial can be temporary and a stored choice waits for it to change. A listing that would close an open catalog is
/// no place for a kept denial either, and asks again. No answer is never kept. A denial is kept only while the session
/// token it was given for is the stored one. Callers that ask about one account at the same time, with the same token,
/// share one request.
public struct EveryoneAudiencePermission: Sendable {
    private actor Answers {
        /// A permit or a denial, and the session token it was given for. It is compared for equality and never logged.
        private struct Kept {
            let answer: EveryoneAudienceAnswer
            let session: String?
        }

        private struct Question: Equatable {
            let task: Task<EveryoneAudienceAnswer, Never>
            let session: String?
        }

        private var kept: [String: Kept] = [:]
        private var asking: [String: Question] = [:]

        func answer(for sub: String, session: @Sendable () async -> String?, keepsDenial: Bool,
                    ask: @escaping @Sendable (String) async -> EveryoneAudienceAnswer) async -> EveryoneAudienceAnswer {
            // Before what is kept is looked at: nothing below waits until the question is out.
            let session = await session()
            if let known = kept[sub], known.answer == .permitted || (keepsDenial && known.session == session) {
                return known.answer
            }
            let shared = asking[sub].flatMap { $0.session == session ? $0 : nil }
            let question = shared ?? Question(task: Task { await ask(sub) }, session: session)
            asking[sub] = question
            let answer = await question.task.value
            // Gone when another caller of the same request came first, when a later token's question took its place, or
            // with `forget(_:)` while it was out.
            if asking[sub] == question {
                asking[sub] = nil
                let keeps = answer == .permitted || (answer == .denied && keepsDenial)
                kept[sub] = keeps ? Kept(answer: answer, session: session) : nil
            }
            return answer
        }

        func forget(_ sub: String) {
            kept[sub] = nil
            asking[sub] = nil
        }

        func forgetDenial(_ sub: String) {
            if kept[sub]?.answer == .denied { kept[sub] = nil }
        }
    }

    private let session: @Sendable () async -> String?
    private let ask: @Sendable (_ sub: String) async -> EveryoneAudienceAnswer
    private let answers = Answers()

    /// - Parameter session: The stored session token, read before each question: a denial is kept for that token alone.
    /// - Parameter ask: Asks whether the account `sub` may publish for everyone. It never throws: a question that gets
    ///   no answer is `.noAnswer`.
    public init(session: @escaping @Sendable () async -> String? = { nil },
                ask: @escaping @Sendable (_ sub: String) async -> EveryoneAudienceAnswer) {
        self.session = session
        self.ask = ask
    }

    /// - Parameter keepsDenial: Whether a denial may be kept, and a kept one used: false for an account with a stored
    ///   choice, and before a catalog is closed on a denial: each is asked about again every time.
    public func answer(sub: String, keepsDenial: Bool) async -> EveryoneAudienceAnswer {
        await answers.answer(for: sub, session: session, keepsDenial: keepsDenial, ask: ask)
    }

    /// Drops what is kept for the account, and keeps no answer still on its way: the node refused its catalog for
    /// everyone (`CatalogTagError.everyoneNotPermitted`), so a kept permit is out of date.
    public func forget(sub: String) async {
        await answers.forget(sub)
    }

    /// Drops a kept denial of the account, and nothing else: the creator asked to look again.
    public func forgetDenial(sub: String) async {
        await answers.forgetDenial(sub)
    }
}

/// Why new content can't be protected or listed for everyone on Arkavo though the creator chose it. It stops
/// before any prompt, sealing or upload: the audience is never another one than the creator chose.
public enum EveryoneAudienceRefusal: Error, Equatable, Sendable {
    /// The platform denied it.
    case notPermitted
    /// The platform gave no answer.
    case unanswered
}

/// The creator's choice of everyone on Arkavo for an account's catalog, kept per account on this device under one
/// storage key as `[sub: true]`; an account with no entry has not chosen it. With `remembersTurnedOff` a choice
/// the creator turned off stays as `false`, which is no choice either, only not the same as a device where it was never
/// made.
///
/// While `isEnabled` a stored choice is followed or nothing new is protected or listed: `isEveryone(sub:)` is true when
/// `permission` permits it and throws otherwise, so no recording and no listing ever gets another audience than the
/// creator chose. With `isEnabled` off a stored choice is neither read nor forgotten, and the account's audience is the
/// one it has without it.
public struct CatalogAudienceChoice: Sendable {
    let storage: any PublishingStorage
    let key: String
    let permission: EveryoneAudiencePermission
    /// Off, the choice is offered to no account and counts for none, whatever is stored, and `permission` is never
    /// asked.
    let isEnabled: Bool
    /// Off, turning the choice off stores nothing.
    let remembersTurnedOff: Bool

    public init(storage: any PublishingStorage, key: String, permission: EveryoneAudiencePermission, isEnabled: Bool = false,
                remembersTurnedOff: Bool = false) {
        self.storage = storage
        self.key = key
        self.permission = permission
        self.isEnabled = isEnabled
        self.remembersTurnedOff = remembersTurnedOff
    }

    /// Only a stored Boolean `true` is a choice, and only a stored `false` one that was turned off. A number or a
    /// string that would read as either is ignored, as is anything else under the key.
    private var stored: [String: Bool] {
        storage.dictionary(forKey: key).compactMapValues { value in
            if Self.isBoolean(value, kCFBooleanTrue) { return true }
            return remembersTurnedOff && Self.isBoolean(value, kCFBooleanFalse) ? false : nil
        }
    }

    /// Core Foundation has one object for each Boolean, and a property list keeps them apart from the numbers 1 and 0.
    private static func isBoolean(_ value: Any, _ boolean: CFBoolean) -> Bool {
        (value as AnyObject) === boolean
    }

    /// What the creator last chose for the account's catalog on this device; false until they choose it.
    public func isChosen(sub: String) -> Bool {
        stored[sub] == true
    }

    /// Whether the creator turned the choice off for the account's catalog on this device; false where nothing is
    /// stored.
    public func isTurnedOff(sub: String) -> Bool {
        stored[sub] == false
    }

    /// Whether the creator has said neither on this device: a catalog another device opened to everyone then waits for
    /// the answer. Never while `remembersTurnedOff` is off, which can't tell it from a choice turned off.
    public func isUndecided(sub: String) -> Bool {
        remembersTurnedOff && stored[sub] == nil
    }

    /// Stores the creator's choice. With `remembersTurnedOff` a choice of not everyone is stored too, whether or not
    /// one was stored before, so a creator closes a catalog another device opened in one step.
    public func setChosen(_ everyone: Bool, sub: String) {
        var all = stored
        let choice: Bool? = everyone ? true : remembersTurnedOff ? false : nil
        guard all[sub] != choice else { return }
        all[sub] = choice
        storage.setObject(all, forKey: key)
    }

    /// Whether to offer the account the choice: while a choice is stored, whatever the platform says and
    /// without asking it, so the creator can always turn it off; without one, only when `permission` permits it.
    /// Signed out, or with `isEnabled` off, never.
    public func isOffered(sub: String?) async -> Bool {
        guard isEnabled, let sub else { return false }
        if isChosen(sub: sub) { return true }
        return await answer(sub: sub, keepsDenial: true) == .permitted
    }

    /// The creator asked to look again: the next `isOffered(sub:)` asks again after a denial. A permit stays.
    public func askAgain(sub: String?) async {
        guard isEnabled, let sub else { return }
        await permission.forgetDenial(sub: sub)
    }

    /// Whether new content of the account is for everyone signed in to Arkavo: what `CatalogAudience.resolve` takes as
    /// `everyone`. False without a stored choice, with nothing asked. With one it is
    /// true only when `permission` permits it, and any other answer throws an `EveryoneAudienceRefusal`: the caller
    /// stops there, and never goes on with another audience. Taking content down never asks.
    public func isEveryone(sub: String?) async throws(EveryoneAudienceRefusal) -> Bool {
        guard isEnabled, let sub, isChosen(sub: sub) else { return false }
        switch await answer(sub: sub, keepsDenial: false) {
        case .permitted: return true
        case .denied: throw .notPermitted
        case .noAnswer: throw .unanswered
        }
    }

    /// Whether a listing may close the account's catalog that is open to everyone on Arkavo to its own audience, asked
    /// only when one would. True when the creator turned the choice off on this device, with nothing asked. Without a
    /// choice `permission` decides: a permitted account can keep the catalog open, so false, and the creator chooses
    /// first; a denied one can't, so its listings go on for its own audience. No answer throws: a catalog is never
    /// closed on a guess.
    public func mayCloseCatalog(sub: String) async throws(EveryoneAudienceRefusal) -> Bool {
        guard isEnabled, !isTurnedOff(sub: sub) else { return true }
        switch await answer(sub: sub, keepsDenial: false) {
        case .permitted: return false
        case .denied: return true
        case .noAnswer: throw .unanswered
        }
    }

    /// `permission`'s answer; none for an id that can have no official attribute, with nothing asked.
    private func answer(sub: String, keepsDenial: Bool) async -> EveryoneAudienceAnswer {
        guard CatalogAudience.officialAttribute(subject: sub) != nil else { return .noAnswer }
        return await permission.answer(sub: sub, keepsDenial: keepsDenial)
    }

    /// Removes what is stored for the account `sub`, whatever it is: its account was deleted. Other accounts' entries
    /// stay as they are, and nothing is left under the key once it holds none.
    public static func forget(sub: String, in storage: any PublishingStorage, key: String) {
        var all = storage.dictionary(forKey: key)
        guard all.removeValue(forKey: sub) != nil else { return }
        storage.setObject(all.isEmpty ? nil : all, forKey: key)
    }
}
