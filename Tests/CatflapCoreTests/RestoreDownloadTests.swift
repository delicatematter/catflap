import Darwin
import Foundation
import Testing
import os

@testable import CatflapCore
@testable import CatflapShared

/// Plays Apple's CDN in memory: serves each ask at once, in 64 KiB pieces.
/// Each image is keyed by its URL, so tests can run side by side.
final class FakeCDN: URLProtocol, @unchecked Sendable {
    struct Image {
        var length: Int64
        /// Honors `Range`; off, it sends the whole image with a 200.
        var ranges = true
        /// The connection breaks once, before this byte.
        var cut: Int64?
        /// Bytes sent, and bytes the VM host's end of the pipe read.
        var sent: Int64 = 0
        var read: Int64 = 0
        var mostHeld: Int64 = 0
        /// Signaled after each answer.
        let answered = DispatchSemaphore(value: 0)
    }

    static let images = OSAllocatedUnfairLock<[URL: Image]>(initialState: [:])

    static func byte(_ i: Int64) -> UInt8 { UInt8(i % 251) }
    /// Any 64 KiB of the image, from its offset modulo 251.
    static let pattern = Data((0..<Int64(64 << 10) + 251).map(byte))

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let image = Self.images.withLock({ $0[url] }) else { return }
        var first: Int64 = 0, last = image.length - 1
        let asked = request.value(forHTTPHeaderField: "Range")?.wholeMatch(of: /bytes=([0-9]+)-([0-9]+)/)
        if image.ranges, let asked, let a = Int64(asked.1), let b = Int64(asked.2) {
            first = a
            last = min(b, image.length - 1)
        }
        let ranged = image.ranges && asked != nil
        var headers = ["Content-Length": "\(last + 1 - first)"]
        if ranged { headers["Content-Range"] = "bytes \(first)-\(last)/\(image.length)" }
        let response = HTTPURLResponse(url: url, statusCode: ranged ? 206 : 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var at = first
        while at <= last {
            if image.cut == at {
                Self.images.withLock { $0[url]?.cut = nil }
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                image.answered.signal()
                return
            }
            let n = min(Int64(64 << 10), last + 1 - at, image.cut.map { $0 > at ? $0 - at : .max } ?? .max)
            client?.urlProtocol(self, didLoad: Self.pattern.subdata(in: Int(at % 251)..<Int(at % 251 + n)))
            at += n
            Self.images.withLock { all in
                all[url]?.sent += n
                if let i = all[url] { all[url]?.mostHeld = max(i.mostHeld, i.sent - i.read) }
            }
        }
        client?.urlProtocolDidFinishLoading(self)
        image.answered.signal()
    }
}

@Suite struct RestoreDownloadTests {
    /// Downloads `length` bytes into a pipe whose reader takes nothing until
    /// the CDN has answered an ask, as a VM host busy writing its disk.
    /// A download that got some bytes and broke goes on from there.
    func download(length: Int64, size: Int64? = nil, chunk: Int64, ranges: Bool = true, cut: Int64? = nil) async throws -> FakeCDN.Image {
        let url = URL(string: "https://updates.example/\(UUID().uuidString).ipsw")!
        FakeCDN.images.withLock { $0[url] = FakeCDN.Image(length: length, ranges: ranges, cut: cut) }
        defer { _ = FakeCDN.images.withLock { $0.removeValue(forKey: url) } }
        let answered = FakeCDN.images.withLock { $0[url]!.answered }
        let source = AppleRestoreImages(chunk: chunk) {
            let c = URLSessionConfiguration.ephemeral
            c.protocolClasses = [FakeCDN.self]
            return c
        }
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let ended = OSAllocatedUnfairLock(initialState: false)
        let readAll = OneShot<(Int64, Bool)>()
        Thread.detachNewThread {
            var read: Int64 = 0, intact = true
            var buf = [UInt8](repeating: 0, count: 64 << 10)
            while true {
                answered.wait()
                let sent = FakeCDN.images.withLock { $0[url]?.sent ?? 0 }
                let toEnd = ended.withLock { $0 }
                while toEnd || read < sent {
                    let n = Darwin.read(reader.fileDescriptor, &buf, buf.count)
                    guard n > 0 else {
                        _ = readAll.set(.success((read, intact)))
                        return
                    }
                    let from = read
                    intact = intact && buf[..<n].enumerated().allSatisfy { $0.element == FakeCDN.byte(from + Int64($0.offset)) }
                    read += Int64(n)
                    let now = read
                    FakeCDN.images.withLock { $0[url]?.read = now }
                }
            }
        }
        let image = RestoreImage(build: "26C62", version: "27.3", url: url)
        let last = OSAllocatedUnfairLock<Int64>(initialState: 0)
        let result = await Result {
            var from: Int64 = 0
            while true {
                do {
                    return try await source.download(image, size: size ?? length, from: from, to: pipe.fileHandleForWriting) { got in
                        last.withLock { $0 = got }
                    }
                } catch {
                    let at = last.withLock { $0 }
                    guard at > from else { throw error }
                    from = at
                }
            }
        }
        try pipe.fileHandleForWriting.close()
        ended.withLock { $0 = true }
        answered.signal()
        let (read, intact) = try await readAll.value()
        try reader.close()
        try result.get()
        #expect(intact)
        #expect(read == length)
        #expect(last.withLock { $0 } == length)
        return FakeCDN.images.withLock { $0[url]! }
    }

    @Test func aSlowVMHostHoldsAtMostOneChunkInTheApp() async throws {
        let chunk: Int64 = 1 << 20
        let served = try await download(length: 32 << 20 + 12345, chunk: chunk)
        // The range in flight, and what the pipe buffers.
        #expect(served.mostHeld <= chunk + (1 << 20))
    }

    @Test func aDownloadThatBreaksInTheMiddleOfARangeGoesOnFromItsLastByte() async throws {
        let length: Int64 = 4 << 20 + 12345
        let served = try await download(length: length, chunk: 1 << 20, cut: 2 << 20 + 100_001)
        #expect(served.cut == nil && served.sent < length + 1 << 20, "at most the broken range came again")
    }

    @Test func anImageOfAnotherLengthFailsTheDownload() async throws {
        await #expect(throws: CatflapError.self) {
            _ = try await download(length: 4 << 20, size: 4 << 20 - 1, chunk: 1 << 20)
        }
    }

    @Test func aCDNThatIgnoresTheRangeFailsTheDownload() async throws {
        await #expect(throws: CatflapError.self) {
            _ = try await download(length: 4 << 20, chunk: 1 << 20, ranges: false)
        }
    }
}

extension Result where Failure == any Error {
    fileprivate init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
