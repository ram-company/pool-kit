@_spi(PoolCLI) public import PoolPeople
import Synchronization

/// A people store that lives as long as the process: for tests, and for a client's own previews.
@_spi(PoolCLI) public final class InMemoryPeopleStore: PeopleStore {
    private let record: Mutex<PeopleRecord>

    public init(_ record: PeopleRecord = PeopleRecord()) {
        self.record = Mutex(record)
    }

    public func load() -> PeopleRecord {
        record.withLock { $0 }
    }

    public func save(_ record: PeopleRecord, replacing revision: Int) throws(PeopleError) {
        let saved = self.record.withLock { current in
            guard current.revision == revision else { return false }
            current = record
            return true
        }
        guard saved else { throw .changed }
    }
}

/// A people store that lets another writer in just before its first save, once.
@_spi(PoolCLI) public final class InterruptedPeopleStore: PeopleStore {
    public let base: InMemoryPeopleStore
    private let other = Mutex<(@Sendable (InMemoryPeopleStore) -> Void)?>(nil)

    public init(_ base: InMemoryPeopleStore) { self.base = base }

    public func beforeNextSave(_ write: @escaping @Sendable (InMemoryPeopleStore) -> Void) { other.withLock { $0 = write } }

    public func load() throws(PeopleError) -> PeopleRecord { base.load() }

    public func save(_ record: PeopleRecord, replacing revision: Int) throws(PeopleError) {
        let write = other.withLock { waiting in
            defer { waiting = nil }
            return waiting
        }
        write?(base)
        try base.save(record, replacing: revision)
    }
}

/// A people store whose next read fails once a save has gone through, when armed: what another
/// process changing the file between a command's save and its follow-up look does to the command.
@_spi(PoolCLI) public final class ForgetfulPeopleStore: PeopleStore {
    public let base: InMemoryPeopleStore
    private let state = Mutex((armed: false, failNext: false))

    public init(_ base: InMemoryPeopleStore) { self.base = base }

    public func arm() { state.withLock { $0.armed = true } }

    public func load() throws(PeopleError) -> PeopleRecord {
        let fail = state.withLock { state in
            defer { state.failNext = false }
            return state.failNext
        }
        if fail { throw .storeUnreadable("made to fail") }
        return base.load()
    }

    public func save(_ record: PeopleRecord, replacing revision: Int) throws(PeopleError) {
        try base.save(record, replacing: revision)
        state.withLock { if $0.armed { $0 = (false, true) } }
    }
}
