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
    static let systemMarker = "catflap-system "
    /// A longer line cannot be the marker, so it is passed through unheld.
    static let maxHeld = 64 * 1024

    /// Takes the first system line out of the output. The Linux init always
    /// prints one before the job starts, so a job cannot print the first; a
    /// later one is the job's output.
    var takesSystem = false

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

    /// Returns the bytes to show the caller, and the words after the system
    /// line's marker if this read ended it: raw, since the image wrote them.
    mutating func feed(_ data: Data) -> (shown: Data, system: String?) {
        var out = Data()
        var system: String?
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
            if takesSystem, line.starts(with: Data(Self.systemMarker.utf8)) {
                takesSystem = false
                system = String(decoding: line.dropFirst(Self.systemMarker.utf8.count), as: UTF8.self)
            } else if let code = Self.code(line) {
                heldMarker = (line, code)
            } else {
                payNewline(into: &out)
                out.append(line)
                owedNewline = true
            }
        }
        guard !rest.isEmpty else { return (out, system) }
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
        return (out, system)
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

/// Removes terminal control sequences and bytes, so a job cannot drive the
/// terminal that shows its output, and a colored line reads as its text. A
/// sequence is CSI (`ESC [` to its final byte), OSC (`ESC ]` to BEL or
/// `ESC \`) or a two-byte escape. It ends early, and is dropped whole, at a
/// byte that cannot belong to it: a newline always does. Then C0 and C1 bytes
/// go, except tab and newline. C1 counts as UTF-8 (C2 80 to C2 9F), as a lone
/// byte, and in overlong forms; invalid lead bytes go too. Other UTF-8 passes.
/// Output is never longer than input.
public struct TerminalFilter: Sendable {
    private enum Sequence: Sendable { case none, escape, csi, osc, oscEscape }
    private var sequence = Sequence.none
    /// A lead byte whose next byte decides whether it is valid.
    private var lead: UInt8?
    private var continuations = 0

    public init() {}

    public mutating func filter(_ data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count)
        for b in data {
            if sequence != .none, consumed(b) { continue }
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
            case 0x1B: sequence = .escape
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

    /// Whether `b` belongs to the sequence under way. If not, the sequence is
    /// dropped and `b` is judged as ordinary output.
    private mutating func consumed(_ b: UInt8) -> Bool {
        switch sequence {
        case .none:
            return false
        case .escape:
            switch b {
            case 0x5B: sequence = .csi
            case 0x5D: sequence = .osc
            case 0x20...0x2F: break
            case 0x30...0x7E: sequence = .none
            default: sequence = .none; return false
            }
        case .csi:
            switch b {
            case 0x20...0x3F: break
            case 0x40...0x7E: sequence = .none
            default: sequence = .none; return false
            }
        case .osc:
            switch b {
            case 0x07: sequence = .none
            case 0x1B: sequence = .oscEscape
            case 0x0A: sequence = .none; return false
            default: break
            }
        case .oscEscape:
            // ESC not followed by a backslash starts a new sequence.
            sequence = b == 0x5C ? .none : .escape
            return b == 0x5C || consumed(b)
        }
        return true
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
