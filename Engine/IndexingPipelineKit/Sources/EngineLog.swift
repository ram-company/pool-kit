import Foundation
import os
import Synchronization

// MARK: - EngineLog

/// Where the engine modules write their diagnostics.
///
/// The engine is compiled by both PoolKit and the Pool app, so it cannot depend on the app's
/// logger. By default lines go to the unified log with private payloads. A host installs a sink
/// once at launch to route them elsewhere: the Pool app forwards them to its own log file.
public enum EngineLog {

    // MARK: Types

    public enum Level: Sendable {
        case debug
        case info
        case warning
        case error
    }

    /// `message` is a closure so a host that drops a level never builds the string. `error` is the
    /// failure a line reports, for the host to describe in its own way.
    public typealias Sink = @Sendable (_ level: Level,
                                       _ message: () -> String,
                                       _ context: [String: String],
                                       _ error: (any Error)?,
                                       _ file: String,
                                       _ function: String,
                                       _ line: Int) -> Void

    /// A host's rule for counts of the person's items in log lines. The Pool app withholds them
    /// while its index may hold photos that are not Pool media.
    public struct CountRule: Sendable {
        /// Whether a line that is only counts is written without them.
        public var leavesCountsOut: @Sendable () -> Bool
        /// How one count is written inside a line.
        public var text: @Sendable (Int) -> String

        public init(leavesCountsOut: @escaping @Sendable () -> Bool, text: @escaping @Sendable (Int) -> String) {
            self.leavesCountsOut = leavesCountsOut
            self.text = text
        }
    }

    private struct Host {
        var sink: Sink?
        var counts: CountRule?
    }

    // MARK: Static Properties

    private static let host = Mutex(Host())

    @TaskLocal private static var isWritingToSink = false

    // MARK: Static Properties

    public static var leavesCountsOut: Bool {
        host.withLock { $0.counts }?.leavesCountsOut() ?? false
    }

    // MARK: Static Functions

    /// Replaces the default unified-log output. Pass nil to restore it. The count rule goes in with
    /// the sink, so no count reaches the host's log before the host's rule applies.
    public static func install(_ newSink: Sink?, counts: CountRule? = nil) {
        host.withLock { $0 = Host(sink: newSink, counts: counts) }
    }

    public static func loggableCount(_ count: Int) -> String {
        host.withLock { $0.counts }?.text(count) ?? "\(count)"
    }

    static func write(_ level: Level,
                      _ message: () -> String,
                      context: Any?,
                      error: (any Error)?,
                      category: String,
                      file: String,
                      function: String,
                      line: Int) {
        var fields = flatten(context)
        // A sink that logs through the engine would call itself without end: its own lines go to the unified log.
        if !isWritingToSink, let sink = host.withLock({ $0.sink }) {
            $isWritingToSink.withValue(true) {
                sink(level, message, fields, error, file, function, line)
            }
            return
        }
        if let error {
            fields["error"] = String(describing: error)
        }
        let logger = Logger(subsystem: "day.pool.engine", category: category)
        let text = message()
        let rendered = fields.isEmpty
            ? text
            : text + " " + fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        switch level {
        case .debug: logger.debug("\(rendered, privacy: .private)")
        case .info: logger.info("\(rendered, privacy: .private)")
        case .warning: logger.warning("\(rendered, privacy: .private)")
        case .error: logger.error("\(rendered, privacy: .private)")
        }
    }

    private static func flatten(_ context: Any?) -> [String: String] {
        guard let context else {
            return [:]
        }
        if let dictionary = context as? [String: Any] {
            return dictionary.mapValues { String(describing: $0) }
        }
        return ["context": String(describing: context)]
    }
}

// MARK: - EngineLogger

/// The call shape the engine sources use (`log.info("…", context: [...])`).
struct EngineLogger: Sendable {
    let category: String

    func debug(_ message: @autoclosure () -> String,
               context: Any? = nil,
               file: String = #fileID,
               function: String = #function,
               line: Int = #line) {
        EngineLog.write(
            .debug,
            message,
            context: context,
            error: nil,
            category: category,
            file: file,
            function: function,
            line: line,
        )
    }

    func info(_ message: @autoclosure () -> String,
              context: Any? = nil,
              file: String = #fileID,
              function: String = #function,
              line: Int = #line) {
        EngineLog.write(
            .info,
            message,
            context: context,
            error: nil,
            category: category,
            file: file,
            function: function,
            line: line,
        )
    }

    func warning(_ message: @autoclosure () -> String,
                 context: Any? = nil,
                 file: String = #fileID,
                 function: String = #function,
                 line: Int = #line) {
        EngineLog.write(
            .warning,
            message,
            context: context,
            error: nil,
            category: category,
            file: file,
            function: function,
            line: line,
        )
    }

    func error(_ message: @autoclosure () -> String,
               error: (any Error)? = nil,
               context: Any? = nil,
               file: String = #fileID,
               function: String = #function,
               line: Int = #line) {
        EngineLog.write(
            .error,
            message,
            context: context,
            error: error,
            category: category,
            file: file,
            function: function,
            line: line,
        )
    }
}

let log = EngineLogger(category: "IndexingPipelineKit")

// MARK: - EngineModuleLogger

/// Lets the other engine modules write through the same sink without a public `log` symbol,
/// which would clash with the Pool app's own `log`.
public struct EngineModuleLogger: Sendable {
    private let base: EngineLogger

    public init(category: String) {
        base = EngineLogger(category: category)
    }

    public func debug(_ message: @autoclosure () -> String,
                      context: Any? = nil,
                      file: String = #fileID,
                      function: String = #function,
                      line: Int = #line) {
        base.debug(message(), context: context, file: file, function: function, line: line)
    }

    public func info(_ message: @autoclosure () -> String,
                     context: Any? = nil,
                     file: String = #fileID,
                     function: String = #function,
                     line: Int = #line) {
        base.info(message(), context: context, file: file, function: function, line: line)
    }

    public func warning(_ message: @autoclosure () -> String,
                        context: Any? = nil,
                        file: String = #fileID,
                        function: String = #function,
                        line: Int = #line) {
        base.warning(message(), context: context, file: file, function: function, line: line)
    }

    public func error(_ message: @autoclosure () -> String,
                      error: (any Error)? = nil,
                      context: Any? = nil,
                      file: String = #fileID,
                      function: String = #function,
                      line: Int = #line) {
        base.error(message(), error: error, context: context, file: file, function: function, line: line)
    }
}
