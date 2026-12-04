import Darwin
public import Foundation
public import PoolIndex
import Synchronization

/// One indexer per index file across processes, so a manual run and the background service never
/// embed the same photos twice. The kernel releases the lock when the process exits, even on a crash.
@_spi(PoolCLI) public final class IndexLock: Sendable {
    private let descriptor: Int32
    private let held = Mutex(true)
    /// The lock file sits beside the index under the index's name and this.
    public static let suffix = ".lock"

    public convenience init(for database: URL) throws(IndexError) {
        try self.init(for: database, retries: 5)
    }

    /// `retries`: more attempts, 20 ms apart, for a lock that is only probed for an instant.
    package init(for database: URL, retries: Int) throws(IndexError) {
        let path = database.path + Self.suffix
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw .io("Cannot open \(path)") }
        // A search asking who holds the lock takes it shared for an instant: that is not an indexer.
        var locked = flock(descriptor, LOCK_EX | LOCK_NB) == 0
        for _ in 0..<retries where !locked && errno == EWOULDBLOCK {
            usleep(20_000)
            locked = flock(descriptor, LOCK_EX | LOCK_NB) == 0
        }
        // Only another holder is contention; a volume that cannot lock is a failure, not a wait.
        if !locked, errno != EWOULDBLOCK {
            let reason = String(cString: strerror(errno))
            close(descriptor)
            throw .io("Cannot lock \(path): \(reason)")
        }
        guard locked else {
            var buffer = [UInt8](repeating: 0, count: 32)
            let count = pread(descriptor, &buffer, buffer.count, 0)
            close(descriptor)
            let pid = Int32(String(decoding: buffer.prefix(max(0, count)), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            throw .indexerRunning(pid: pid)
        }
        let pid = Array("\(getpid())\n".utf8)
        ftruncate(descriptor, 0)
        _ = pwrite(descriptor, pid, pid.count, 0)
        self.descriptor = descriptor
    }

    /// Waits until no other process indexes this database, checking every few seconds.
    public static func acquire(
        for database: URL,
        waiting: Bool,
        onWait: (Int32) -> Void = { _ in },
    ) async throws(IndexError) -> IndexLock {
        try await acquire(for: database, waiting: waiting, onWait: onWait) { try await Task.sleep(for: $0) }
    }

    package static func acquire(
        for database: URL, waiting: Bool, retries: Int = 5, onWait: (Int32) -> Void, sleep: (Duration) async throws -> Void,
    ) async throws(IndexError) -> IndexLock {
        while true {
            do throws(IndexError) {
                return try IndexLock(for: database, retries: retries)
            } catch .indexerRunning(let pid) where waiting {
                onWait(pid)
                guard (try? await sleep(.seconds(5))) != nil else { throw .cancelled }
            }
        }
    }

    /// The pid of the process indexing this database now, or nil when none is. Only probes: a shared
    /// lock attempt never blocks a starting indexer for long and never rewrites the pid.
    public static func holder(for database: URL) -> Int32? {
        let descriptor = open(database.path + suffix, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_SH | LOCK_NB) != 0 else {
            flock(descriptor, LOCK_UN)
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: 32)
        let count = pread(descriptor, &buffer, buffer.count, 0)
        return Int32(String(decoding: buffer.prefix(max(0, count)), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Lets go of the lock now, from any thread, once however often it is called; ending the object does too.
    public func release() {
        // Unlocked inside the critical section: a second caller returns only once the kernel has let go.
        held.withLock { held in
            guard held else { return }
            flock(descriptor, LOCK_UN)
            close(descriptor)
            held = false
        }
    }

    deinit {
        release()
    }
}
