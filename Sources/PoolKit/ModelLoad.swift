public import Foundation

/// Where loading the search model in this process stands, as `PhotoIndex.modelLoad` reports it. The first Neural Engine
/// load after an install compiles the model for the device, about 30 s on an iPhone 17 Pro Max and longer on older
/// chips; later loads take well under a second. `prepare()` does that compile, so the first pass or search does not wait
/// for it. A value of its own, beside `modelDownload` and `status`: each stage of getting search ready has one.
public enum ModelLoad: Sendable, Hashable {
    /// No load has started in this process, or the last one was cancelled.
    case notLoaded
    /// The first load since the app was installed or updated: Core ML compiles the model and says nothing while it
    /// does, so this says when it began and how long it usually takes. It can run past the end of `expected`.
    case compiling(expected: ClosedRange<Date>)
    /// A load of a model compiled before.
    case loading
    /// The model has loaded or compiled in this process, so the next load is quick unless iOS dropped its compile cache.
    case loaded
    /// The last load failed with `error`, which the call that started it threw too.
    case failed(PhotoIndexError)

    /// How long a first compile usually takes: 29.7 s measured on an iPhone 17 Pro Max with PoolKit 0.5.0.
    static let expectedCompile: TimeInterval = 30

    enum Event {
        case started(compiles: Bool, at: Date)
        case finished
        case failed(PhotoIndexError)
        case cancelled
    }

    var isUnderWay: Bool {
        switch self {
        case .compiling, .loading: true
        case .notLoaded, .loaded, .failed: false
        }
    }

    /// Two failures are equal when their codes are: a view does not redraw for a new message with the same code.
    public static func == (one: ModelLoad, other: ModelLoad) -> Bool {
        switch (one, other) {
        case (.notLoaded, .notLoaded), (.loading, .loading), (.loaded, .loaded): true
        case (.compiling(let one), .compiling(let other)): one == other
        case (.failed(let one), .failed(let other)): one.code == other.code
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .notLoaded: hasher.combine(0)
        case .compiling(let expected): hasher.combine(1); hasher.combine(expected.lowerBound); hasher.combine(expected.upperBound)
        case .loading: hasher.combine(2)
        case .loaded: hasher.combine(3)
        case .failed(let error): hasher.combine(4); hasher.combine(error.code)
        }
    }
}

/// The loads under way in a process, from `prepare()`'s compile, a pass and the embeddings calls: they overlap, so the
/// value settles only when the last one ends. A load that ended well wins over one cancelled or failed beside it.
struct ModelLoads {
    private(set) var now = ModelLoad.notLoaded
    private var beforeLoads = ModelLoad.notLoaded
    private var underWay = 0
    private var outcome: Outcome?

    private enum Outcome {
        case finished
        case failed(PhotoIndexError)
        case cancelled
    }

    /// The one transition.
    mutating func apply(_ event: ModelLoad.Event) {
        switch event {
        case .started(let compiles, let date):
            if underWay == 0 {
                beforeLoads = now
                outcome = nil
            }
            underWay += 1
            if compiles, !now.isCompiling {
                now = .compiling(expected: date...date.addingTimeInterval(ModelLoad.expectedCompile))
            } else if !now.isUnderWay {
                now = .loading
            }
        case .finished: end(.finished)
        case .failed(let error): end(.failed(error))
        case .cancelled: end(.cancelled)
        }
    }

    private mutating func end(_ ended: Outcome) {
        guard underWay > 0 else { return }
        underWay -= 1
        switch (outcome, ended) {
        case (.finished?, _): break
        case (_, .finished), (nil, _), (.cancelled?, .failed): outcome = ended
        default: break
        }
        guard underWay == 0, let outcome else { return }
        switch outcome {
        case .finished: now = .loaded
        case .failed(let error): now = .failed(error)
        case .cancelled: now = beforeLoads
        }
    }
}

extension ModelLoad {
    var isCompiling: Bool { if case .compiling = self { true } else { false } }
}
