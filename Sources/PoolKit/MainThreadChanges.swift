import Foundation
import Observation
import Synchronization

/// Tells the observers of one property, whose value is stored under a lock, on the main thread. An
/// observer starts listening only after its read returns, so a change told on another thread in between
/// is heard by no one; told on the main thread, it cannot fall between a read there and that start.
final class MainThreadChanges<Subject: Observable & Sendable, Member>: Sendable {
    private let keyPath: any KeyPath<Subject, Member> & Sendable
    private let registrar = ObservationRegistrar()
    private let pending = Mutex(false)

    init(_ keyPath: any KeyPath<Subject, Member> & Sendable) {
        self.keyPath = keyPath
    }

    func access(_ subject: Subject) {
        registrar.access(subject, keyPath: keyPath)
    }

    /// Call after storing the new value. Changes stored before the main thread gets to one are told together.
    func changed(_ subject: Subject) {
        let first = pending.withLock { pending in
            defer { pending = true }
            return !pending
        }
        guard first else { return }
        DispatchQueue.main.async { [self] in
            pending.withLock { $0 = false }
            registrar.withMutation(of: subject, keyPath: keyPath) { }
        }
    }
}
