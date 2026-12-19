import Foundation
import os

/// The last console lines of the last few VMs, and Catflap's own lines, for
/// the Logs window. In memory only: nothing is written to a file or the
/// system log (invariant 4). Lines go through the terminal filter and lose
/// bidi and zero-width characters, since they are shown.
public final class LogBook: Sendable {
    public static let linesKept = 500
    public static let vmsKept = 20
    /// A longer line is cut into pieces of this many bytes.
    public static let lineBytes = 1000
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
    }

    /// Oldest first.
    private let book = OSAllocatedUnfairLock(initialState: [Shaping]())

    public init() {}

    public func feed(_ id: UUID, _ data: Data) {
        book.withLock { all in
            let i = Self.index(id, in: &all)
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
    public func note(_ line: String) {
        name(Self.catflap, "Catflap")
        feed(Self.catflap, Data((line + "\n").utf8))
    }

    public func name(_ id: UUID, _ label: String) {
        book.withLock { all in
            let i = Self.index(id, in: &all)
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

    private static func index(_ id: UUID, in all: inout [Shaping]) -> Int {
        if let i = all.firstIndex(where: { $0.entry.id == id }) { return i }
        let vms = all.filter { $0.entry.id != catflap }
        if id != catflap, vms.count >= vmsKept {
            // The oldest ended VM goes first; if every one runs, the oldest.
            let drop = (vms.first { !$0.entry.running } ?? vms[0]).entry.id
            all.removeAll { $0.entry.id == drop }
        }
        all.append(Shaping(entry: Entry(id: id, label: "", running: true, lines: [])))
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
