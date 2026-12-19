import Foundation
import os

/// Splits the VM's console into lines. The guest init ends with a newline and
/// then "catflap-exit <code>"; both are taken out of the output and the code
/// is kept, so the output is the job's bytes exactly. The newline is there so
/// a job line with no newline cannot swallow the exit line.
///
/// The job controls the console, so it controls this code too: the channel
/// carries the job's own result and nothing may trust it for more.
struct ConsoleParser {
    static let marker = "catflap-exit "
    /// A longer line cannot be the marker, so it is passed through unheld.
    static let maxHeld = 64 * 1024

    /// A line's newline is owed until the next output, since the last one
    /// before the exit line is the init's.
    private var owedNewline = false
    /// A marker line counts only if nothing follows it.
    private var heldMarker: (line: Data, code: Int32)?
    private var exit: Int32?
    private var pending = Data()
    private var passingLongLine = false

    /// The exit code, known once `finish` has run.
    var exitCode: Int32? { exit }

    /// Returns the bytes to show the caller.
    mutating func feed(_ data: Data) -> Data {
        var out = Data()
        var rest = data[...]
        while let nl = rest.firstIndex(of: UInt8(ascii: "\n")) {
            let chunk = rest[rest.startIndex..<nl]
            rest = rest[(nl + 1)...]
            releaseMarker(into: &out)
            if passingLongLine {
                out.append(chunk.last == UInt8(ascii: "\r") ? chunk.dropLast() : chunk)
                owedNewline = true
                passingLongLine = false
                continue
            }
            var line = pending
            line.append(chunk)
            pending = Data()
            // After joining: the \r of a \r\n can arrive in the read before its \n.
            if line.last == UInt8(ascii: "\r") { line.removeLast() }
            if let code = Self.code(line) {
                heldMarker = (line, code)
            } else {
                payNewline(into: &out)
                out.append(line)
                owedNewline = true
            }
        }
        guard !rest.isEmpty else { return out }
        releaseMarker(into: &out)
        if passingLongLine {
            out.append(rest)
        } else {
            // Not yet paid: this may be the start of the exit line.
            pending.append(rest)
            if pending.count > Self.maxHeld {
                payNewline(into: &out)
                out.append(pending)
                pending = Data()
                passingLongLine = true
            }
        }
        return out
    }

    /// Returns what is still held as output and settles the exit code.
    mutating func finish() -> Data {
        var out = Data()
        if let held = heldMarker {
            exit = held.code
            owedNewline = false
            heldMarker = nil
        } else {
            payNewline(into: &out)
        }
        out.append(pending)
        pending = Data()
        return out
    }

    private mutating func payNewline(into out: inout Data) {
        if owedNewline { out.append(UInt8(ascii: "\n")) }
        owedNewline = false
    }

    /// Output after a marker line means the job printed it: show it.
    private mutating func releaseMarker(into out: inout Data) {
        guard let held = heldMarker else { return }
        payNewline(into: &out)
        out.append(held.line)
        owedNewline = true
        heldMarker = nil
    }

    /// An exit status, 0 to 255, in plain digits.
    private static func code(_ line: Data) -> Int32? {
        guard let text = String(data: line, encoding: .utf8), text.hasPrefix(marker) else { return nil }
        let digits = text.dropFirst(marker.count)
        guard (1...3).contains(digits.count), digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
            let code = Int32(digits), code <= 255
        else { return nil }
        return code
    }
}

/// Removes terminal control bytes, C0 and C1 except tab and newline, so a job
/// cannot drive the terminal that shows its output. C1 counts as UTF-8 (C2 80
/// to C2 9F), as a lone byte, and in overlong forms; invalid lead bytes go too.
/// Other UTF-8 passes.
public struct TerminalFilter: Sendable {
    /// A lead byte whose next byte decides whether it is valid.
    private var lead: UInt8?
    private var continuations = 0

    public init() {}

    public mutating func filter(_ data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count)
        for b in data {
            if let l = lead {
                lead = nil
                if Self.secondByteValid(lead: l, b) {
                    out.append(l)
                    out.append(b)
                    continuations = l == 0xC2 ? 0 : (l == 0xE0 ? 1 : 2)
                    continue
                }
                // Drop the lead; `b` is judged on its own below.
            }
            if continuations > 0 {
                if (0x80...0xBF).contains(b) {
                    continuations -= 1
                    out.append(b)
                    continue
                }
                continuations = 0
            }
            switch b {
            case 0x09, 0x0A: out.append(b)
            case 0x00...0x1F, 0x80...0x9F: continue
            case 0xC2, 0xE0, 0xF0: lead = b
            case 0xC3...0xDF: continuations = 1; out.append(b)
            case 0xE1...0xEF: continuations = 2; out.append(b)
            case 0xF1...0xF4: continuations = 3; out.append(b)
            // C0, C1 and F5 to FF never start valid UTF-8.
            case 0xC0, 0xC1, 0xF5...0xFF: continue
            default: out.append(b)
            }
        }
        return out
    }

    /// C2 80 to 9F is C1. E0 80 to 9F and F0 80 to 8F are overlong.
    private static func secondByteValid(lead: UInt8, _ b: UInt8) -> Bool {
        switch lead {
        case 0xC2: (0xA0...0xBF).contains(b)
        case 0xE0: (0xA0...0xBF).contains(b)
        default: (0x90...0xBF).contains(b)
        }
    }
}

/// Starts each line with a VM's short id, so two VMs' output can be told apart.
public struct LinePrefix: Sendable {
    private let prefix: Data
    private var atLineStart = true

    public init(_ id: UUID) { prefix = Data("[\(id.uuidString.prefix(8).lowercased())] ".utf8) }

    public mutating func feed(_ data: Data) -> Data {
        var out = Data()
        for byte in data {
            if atLineStart { out.append(prefix) }
            out.append(byte)
            atLineStart = byte == UInt8(ascii: "\n")
        }
        return out
    }
}

/// Each VM's output for `serve`: its line prefix, and the terminal filter when
/// stdout is a terminal. A VM's entry goes when the VM ends.
public final class VMOutput: Sendable {
    private let tty: Bool
    private let shaping = OSAllocatedUnfairLock(initialState: [UUID: (LinePrefix, TerminalFilter)]())

    public init(tty: Bool) { self.tty = tty }

    public func feed(_ id: UUID, _ data: Data) -> Data {
        shaping.withLock { all in
            var (prefix, filter) = all[id] ?? (LinePrefix(id), TerminalFilter())
            let out = prefix.feed(tty ? filter.filter(data) : data)
            all[id] = (prefix, filter)
            return out
        }
    }

    public func end(_ id: UUID) { shaping.withLock { _ = $0.removeValue(forKey: id) } }

    var count: Int { shaping.withLock { $0.count } }
}
