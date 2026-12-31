import Foundation
import os

/// The last console lines of the last few VMs, and Catflap's own lines, for
/// the Logs window. In memory only (invariant 4); Catflap's own lines also go
/// to the system log sink, a VM's console lines never (they are the job's
/// data, and can hold anything).
/// Lines go through the terminal filter and lose
/// bidi and zero-width characters, since they are shown.
public final class LogBook: Sendable {
    public static let linesKept = 500
    public static let vmsKept = 20
    /// A longer line is cut into pieces of this many bytes.
    public static let lineBytes = 1000
    /// What one VM can add in a second. Shaping lines costs the app far more
    /// than printing them costs a guest.
    public static let bytesPerSecond = 512 * 1024
    /// Catflap's own lines: kept by the same bounds, never dropped for a VM's.
    public static let catflap = UUID(uuidString: "00000000-0000-0000-0000-00000000CA7F")!

    public struct Entry: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var label: String
        public var running: Bool
        public var lines: [String]
    }

    private struct Shaping {
        var entry: Entry
        var filter = TerminalFilter()
        var partial = Data()
        /// The bytes taken since `second`, and if more came than fit.
        var second: ContinuousClock.Instant
        var taken = 0
        var cut = false
    }

    /// Oldest first.
    private let book = OSAllocatedUnfairLock(initialState: [Shaping]())

    private let system: SystemLogSink?
    private let now: @Sendable () -> ContinuousClock.Instant

    public init(system: SystemLogSink? = nil, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.system = system
        self.now = now
    }

    /// Past `bytesPerSecond` the rest of a VM's second is left out, with one line that says so.
    public func feed(_ id: UUID, _ data: Data) {
        let now = now()
        book.withLock { all in
            let i = Self.index(id, in: &all, now)
            if now - all[i].second >= .seconds(1) { (all[i].second, all[i].taken, all[i].cut) = (now, 0, false) }
            if id != Self.catflap, all[i].taken >= Self.bytesPerSecond {
                if !all[i].cut { Self.add(Data("[Catflap left out lines: too many in a second]".utf8), to: &all[i].entry) }
                (all[i].cut, all[i].partial, all[i].filter) = (true, Data(), TerminalFilter())
                return
            }
            all[i].taken += data.count
            var bytes = all[i].partial
            bytes.append(all[i].filter.filter(data))
            var start = bytes.startIndex
            while start < bytes.endIndex {
                let limit = bytes.index(start, offsetBy: Self.lineBytes, limitedBy: bytes.endIndex) ?? bytes.endIndex
                // A newline right after a full line ends that line.
                let searched = limit < bytes.endIndex ? limit + 1 : limit
                if let end = bytes[start..<searched].firstIndex(of: UInt8(ascii: "\n")) {
                    Self.add(bytes[start..<end], to: &all[i].entry)
                    start = end + 1
                } else if limit < bytes.endIndex {
                    // Cut only once the byte after a full line is here: if it
                    // is a newline in a later chunk, the line simply ends.
                    Self.add(bytes[start..<limit], to: &all[i].entry)
                    start = limit
                } else {
                    break
                }
            }
            all[i].partial = Data(bytes[start...])
        }
    }

    /// One of Catflap's own lines.
    public func note(_ line: LogLine) {
        system?.write(line, category: SystemLogCategory(line.text))
        name(Self.catflap, "Catflap")
        feed(Self.catflap, Data((line.text + "\n").utf8))
    }

    public func note(_ line: String) { note(LogLine(line)) }

    public func name(_ id: UUID, _ label: String) {
        let now = now()
        book.withLock { all in
            let i = Self.index(id, in: &all, now)
            all[i].entry.label = label
        }
    }

    /// The VM's output is over.
    public func end(_ id: UUID) {
        book.withLock { all in
            guard let i = all.firstIndex(where: { $0.entry.id == id }) else { return }
            if !all[i].partial.isEmpty { Self.add(all[i].partial, to: &all[i].entry) }
            all[i].partial = Data()
            all[i].entry.running = false
        }
    }

    /// Newest first.
    public var entries: [Entry] { book.withLock { $0.reversed().map(\.entry) } }

    private static func index(_ id: UUID, in all: inout [Shaping], _ now: ContinuousClock.Instant) -> Int {
        if let i = all.firstIndex(where: { $0.entry.id == id }) { return i }
        let vms = all.filter { $0.entry.id != catflap }
        if id != catflap, vms.count >= vmsKept {
            // The oldest ended VM goes first; if every one runs, the oldest.
            let drop = (vms.first { !$0.entry.running } ?? vms[0]).entry.id
            all.removeAll { $0.entry.id == drop }
        }
        all.append(Shaping(entry: Entry(id: id, label: "", running: true, lines: []), second: now))
        return all.count - 1
    }

    private static func add(_ bytes: Data, to entry: inout Entry) {
        var line = String(decoding: bytes, as: UTF8.self)
        line.unicodeScalars.removeAll { s in hidden.contains { $0.contains(s.value) } }
        entry.lines.append(line)
        if entry.lines.count > linesKept { entry.lines.removeFirst(entry.lines.count - linesKept) }
    }

    /// Zero-width marks and bidi controls, which can make a line read as another.
    private static let hidden: [ClosedRange<UInt32>] = [0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069]
}

public enum SystemLogCategory: String, Sendable, CaseIterable {
    case app, github, vm

    /// By the line's own text: a scheduler prefixes its name, the dispatcher
    /// words a VM's start and end.
    init(_ line: String) {
        if line.hasPrefix("github: ") {
            self = .github
        } else if line.hasPrefix("starting ") || line.hasPrefix("ended ") {
            self = .vm
        } else {
            self = .app
        }
    }
}

/// One of Catflap's own lines. A value put in with `\(name: x)` names the
/// owner's code, like a repository or a job, and is private in the system log.
public struct LogLine: Sendable, Equatable, ExpressibleByStringInterpolation {
    public struct Part: Sendable, Equatable {
        public var text: String
        public var isName: Bool
    }

    public var parts: [Part]

    public var text: String { parts.map(\.text).joined() }

    public init(_ text: String) { parts = [Part(text: text, isName: false)] }
    public init(stringLiteral value: String) { self.init(value) }
    public init(stringInterpolation: StringInterpolation) { parts = stringInterpolation.parts }

    /// For the system log, which takes a fixed number of values: the text up
    /// to the first name, then that name and the rest. With a second name,
    /// the rest is private too.
    public var split: (head: String, name: String, tail: String, tailIsPrivate: Bool)? {
        guard let first = parts.firstIndex(where: \.isName) else { return nil }
        let rest = parts[(first + 1)...]
        return (
            parts[..<first].map(\.text).joined(), parts[first].text, rest.map(\.text).joined(),
            rest.contains(where: \.isName)
        )
    }

    public struct StringInterpolation: StringInterpolationProtocol {
        var parts: [Part] = []
        public init(literalCapacity: Int, interpolationCount: Int) {}
        public mutating func appendLiteral(_ s: String) { parts.append(Part(text: s, isName: false)) }
        public mutating func appendInterpolation(_ value: some Any) {
            parts.append(Part(text: String(describing: value), isName: false))
        }
        public mutating func appendInterpolation(name: String) { parts.append(Part(text: name, isName: true)) }
    }
}

/// Where Catflap's own lines go besides the Logs window.
public protocol SystemLogSink: Sendable {
    func write(_ line: LogLine, category: SystemLogCategory)
}

/// The unified system log, read with Console or `log show`. Lines hold no
/// secret and no job output. A name in them is private: `log show` reads
/// `<private>` for it.
public struct OSLogSink: SystemLogSink {
    private static let subsystem = "com.delicatematter.catflap"
    private let loggers = Dictionary(
        uniqueKeysWithValues: SystemLogCategory.allCases.map {
            ($0, Logger(subsystem: OSLogSink.subsystem, category: $0.rawValue))
        })

    private let system: SystemLogSink?

    public init(system: SystemLogSink? = nil) { self.system = system }

    public func write(_ line: LogLine, category: SystemLogCategory) {
        guard let logger = loggers[category] else { return }
        guard let s = line.split else { return logger.log("\(line.text, privacy: .public)") }
        if s.tailIsPrivate {
            logger.log("\(s.head, privacy: .public)\(s.name + s.tail, privacy: .private)")
        } else {
            logger.log("\(s.head, privacy: .public)\(s.name, privacy: .private)\(s.tail, privacy: .public)")
        }
    }
}
