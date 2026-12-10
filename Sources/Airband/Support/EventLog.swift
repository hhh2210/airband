import Foundation
import os

struct LogEntry: Identifiable, Sendable {
    let id = UUID()
    let timestamp: Date
    let message: String

    var formattedTime: String {
        Self.formatter.string(from: timestamp)
    }

    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()
}

/// An EventLog line with two renderings: `verbatim` for the in-memory Diagnostics log, and
/// `redacted` for the unified log, which persists on disk and outlives "Clear".
///
/// Literal text, numbers and Booleans appear in both. Any other interpolated value (device and
/// HID names, error descriptions) is redacted in the unified log unless the call site opts in
/// with `\(public: value)` for app-controlled text such as reasons and profile labels.
struct EventLogMessage: ExpressibleByStringInterpolation, Sendable {
    let verbatim: String
    let redacted: String

    static let redactionMarker = "<redacted>"

    init(stringLiteral value: String) {
        verbatim = value
        redacted = value
    }

    init(stringInterpolation: StringInterpolation) {
        verbatim = stringInterpolation.verbatim
        redacted = stringInterpolation.redacted
    }

    static func + (lhs: EventLogMessage, rhs: EventLogMessage) -> EventLogMessage {
        EventLogMessage(verbatim: lhs.verbatim + rhs.verbatim, redacted: lhs.redacted + rhs.redacted)
    }

    private init(verbatim: String, redacted: String) {
        self.verbatim = verbatim
        self.redacted = redacted
    }

    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var verbatim = ""
        fileprivate var redacted = ""

        init(literalCapacity: Int, interpolationCount: Int) {
            verbatim.reserveCapacity(literalCapacity)
            redacted.reserveCapacity(literalCapacity)
        }

        mutating func appendLiteral(_ literal: String) {
            appendPublic(literal)
        }

        mutating func appendInterpolation<Value: BinaryInteger>(_ value: Value) {
            appendPublic(String(value))
        }

        mutating func appendInterpolation<Value: BinaryFloatingPoint & CustomStringConvertible>(_ value: Value) {
            appendPublic(value.description)
        }

        mutating func appendInterpolation(_ value: Bool) {
            appendPublic(String(value))
        }

        /// App-controlled text that's safe to persist (reasons, FourCC labels, sample rates).
        mutating func appendInterpolation<Value: CustomStringConvertible>(public value: Value) {
            appendPublic(value.description)
        }

        /// Anything else may carry user-chosen names or system error text.
        mutating func appendInterpolation<Value>(_ value: Value) {
            verbatim += String(describing: value)
            redacted += EventLogMessage.redactionMarker
        }

        private mutating func appendPublic(_ text: String) {
            verbatim += text
            redacted += text
        }
    }
}

final class EventLog: @unchecked Sendable {
    static let shared = EventLog()

    private let lock = NSLock()
    private var entries: [LogEntry] = []
    private let maxEntries = 150

    /// Receives the redacted rendering of every entry. By default this is the unified log, so
    /// history survives a quit or crash:
    /// `log show --predicate 'subsystem == "codes.kaeden.airband"' --last 1h`.
    private let persist: @Sendable (String) -> Void

    init(persist: @escaping @Sendable (String) -> Void = EventLog.unifiedLog) {
        self.persist = persist
    }

    private static let systemLog = Logger(subsystem: "codes.kaeden.airband", category: "events")

    @Sendable static func unifiedLog(_ redacted: String) {
        systemLog.notice("\(redacted, privacy: .public)")
    }

    func log(_ message: EventLogMessage) {
        persist(message.redacted)
        let entry = LogEntry(timestamp: Date(), message: message.verbatim)
        lock.lock()
        entries.append(entry)
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        lock.unlock()
    }

    /// Preformatted, app-controlled text such as numeric `String(format:)` lines.
    func log(publicText text: String) {
        log("\(public: text)")
    }

    func snapshot() -> [LogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func formattedDump() -> String {
        snapshot()
            .map { "[\($0.formattedTime)] \($0.message)" }
            .joined(separator: "\n")
    }

    /// Clears the in-memory Diagnostics log. Lines already mirrored to the unified log stay
    /// there (redacted) until macOS rotates them.
    func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}
