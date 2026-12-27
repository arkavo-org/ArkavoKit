import Synchronization
import XCTest

/// Throwaway `UserDefaults` suites for tests, drawn from a small pool of reused names: the system keeps a file for
/// every name ever used, so a name per test would leave thousands of them.
enum ThrowawayDefaults {
    /// The free slots, and how many there are. Handed out first in, first out; one more is made when all are out.
    private struct Slots {
        var free = [0, 1, 2, 3]
        var size = 4
    }

    private static let slots = Mutex(Slots())

    /// This process's part of every name: test processes running at once share the user's preferences, and each would
    /// empty the other's suites. It is the first number whose lock file no other process holds, so the names stay few.
    private static let lane: Int = {
        for lane in 0..<64 {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("ArkavoPublishingTests.lane\(lane)").path
            let file = open(path, O_CREAT | O_RDWR, 0o600)
            guard file >= 0 else { continue }
            // Held until the process ends, which releases it.
            if flock(file, LOCK_EX | LOCK_NB) == 0 { return lane }
            close(file)
        }
        preconditionFailure("no free lane for throwaway defaults")
    }()

    private static func take() -> Int {
        slots.withLock { slots in
            if slots.free.isEmpty {
                slots.free.append(slots.size)
                slots.size += 1
            }
            return slots.free.removeFirst()
        }
    }

    /// A suite name from the pool, emptied now and again when `test` ends, when it goes back to the pool.
    /// For a test that opens the same suite more than once, or passes the name on.
    static func suiteName(for test: XCTestCase) -> String {
        let slot = take()
        let suite = "ArkavoPublishingTests.\(lane).\(slot)"
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        test.addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            slots.withLock { $0.free.append(slot) }
        }
        return suite
    }

    /// An empty suite from the pool, emptied again when `test` ends.
    static func make(for test: XCTestCase) -> UserDefaults {
        guard let defaults = UserDefaults(suiteName: suiteName(for: test)) else {
            preconditionFailure("UserDefaults refused a throwaway suite name")
        }
        return defaults
    }
}
