import Foundation

/// Splits the VM's console into lines. The guest init's last line is
/// "catflap-exit <code>"; it is taken out of the output and kept as the code.
///
/// The job controls the console, so it controls this code too: the channel
/// carries the job's own result and nothing may trust it for more.
struct ConsoleParser {
    static let marker = "catflap-exit "
    /// A longer line cannot be the marker, so it is passed through unheld.
    static let maxHeld = 64 * 1024

    /// A marker line counts only if nothing follows it, so it is held back
    /// until the next output or the end.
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
            var chunk = rest[rest.startIndex..<nl]
            rest = rest[(nl + 1)...]
            if chunk.last == UInt8(ascii: "\r") { chunk = chunk.dropLast() }
            releaseMarker(into: &out)
            if passingLongLine {
                out.append(chunk)
                out.append(UInt8(ascii: "\n"))
                passingLongLine = false
                continue
            }
            var line = pending
            line.append(chunk)
            pending = Data()
            if let code = Self.code(line) {
                heldMarker = (line, code)
            } else {
                out.append(line)
                out.append(UInt8(ascii: "\n"))
            }
        }
        guard !rest.isEmpty else { return out }
        releaseMarker(into: &out)
        if passingLongLine {
            out.append(rest)
        } else {
            pending.append(rest)
            if pending.count > Self.maxHeld {
                out.append(pending)
                pending = Data()
                passingLongLine = true
            }
        }
        return out
    }

    /// Returns a last line that had no newline and settles the exit code.
    mutating func finish() -> Data {
        exit = heldMarker?.code
        heldMarker = nil
        defer { pending = Data() }
        return pending
    }

    /// Output after a marker line means the job printed it: show it as output.
    private mutating func releaseMarker(into out: inout Data) {
        guard let held = heldMarker else { return }
        out.append(held.line)
        out.append(UInt8(ascii: "\n"))
        heldMarker = nil
    }

    private static func code(_ line: Data) -> Int32? {
        guard let text = String(data: line, encoding: .utf8), text.hasPrefix(marker) else { return nil }
        return Int32(text.dropFirst(marker.count))
    }
}
