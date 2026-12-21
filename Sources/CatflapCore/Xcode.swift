import CatflapShared
import Foundation
import Security

/// The Mac's Xcode: the one thing besides Apple's macOS that the base copies
/// from the Mac.
public protocol XcodeSource: Sendable {
    /// Its version, like `27.3 (27C47)`; nil if the Mac has none.
    func installed() -> String?
    /// Throws unless the bundle is Apple's Xcode with its seal intact, so no
    /// file was added to it or changed in it.
    func verify() throws
    /// Every file in the bundle, as tar names it: `Xcode.app/Contents/...`,
    /// directories with a trailing slash.
    func files() throws -> Set<String>
    /// Writes the bundle as a tar archive to `to`, and returns the names the
    /// archive holds.
    func archive(to: FileHandle) async throws -> Set<String>
}

/// `/Applications/Xcode.app`, and no other path.
public struct MacXcode: XcodeSource {
    static let bundle = URL(fileURLWithPath: "/Applications/Xcode.app")

    /// Apple signs Xcode itself, or signs it for the Mac App Store.
    static let requirement = #"identifier "com.apple.dt.Xcode" and (anchor apple or (anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9]))"#

    public init() {}

    public func installed() -> String? {
        let contents = Self.bundle.appending(path: "Contents")
        guard let info = NSDictionary(contentsOf: contents.appending(path: "Info.plist")),
            let version = info["CFBundleShortVersionString"] as? String,
            let build = NSDictionary(contentsOf: contents.appending(path: "version.plist"))?["ProductBuildVersion"] as? String
        else { return nil }
        let v = "\(version) (\(build))"
        return (try? validateXcode(v)) == nil ? nil : v
    }

    public func verify() throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Self.bundle as CFURL, [], &code) == errSecSuccess, let code else {
            throw CatflapError("Xcode: its signature cannot be read")
        }
        var requirement: SecRequirement?
        guard
            SecRequirementCreateWithString(Self.requirement as CFString, [], &requirement)
                == errSecSuccess
        else { throw CatflapError("Xcode: bad requirement") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        var error: Unmanaged<CFError>?
        guard SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &error) == errSecSuccess else {
            let why = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "unknown"
            throw CatflapError("Xcode is not Apple's with its seal intact: \(why)")
        }
    }

    public func files() throws -> Set<String> {
        guard let walk = FileManager.default.enumerator(atPath: Self.bundle.path) else {
            throw CatflapError("Xcode: cannot list the bundle")
        }
        var out: Set<String> = ["Xcode.app/"]
        while let name = walk.nextObject() as? String {
            let type = walk.fileAttributes?[.type] as? FileAttributeType
            out.insert("Xcode.app/" + name + (type == .typeDirectory ? "/" : ""))
        }
        return out
    }

    public func archive(to: FileHandle) async throws -> Set<String> {
        try await withCheckedThrowingContinuation { c in
            Thread.detachNewThread { c.resume(with: Result { try Self.tar(to: to) }) }
        }
    }

    /// `tar -c` of the bundle, its output tee'd to `to` and to `tar -t`, whose
    /// list is what the archive holds.
    private static func tar(to: FileHandle) throws -> Set<String> {
        let create = Process(), list = Process()
        create.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        // No extended attributes or ACLs: only the bundle's files go.
        create.arguments = ["--no-mac-metadata", "-c", "-f", "-", "-C", "/Applications", "Xcode.app"]
        list.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        list.arguments = ["-t", "-f", "-"]
        let created = Pipe(), listIn = Pipe(), listed = Pipe()
        create.standardOutput = created
        create.standardError = FileHandle.nullDevice
        list.standardInput = listIn
        list.standardOutput = listed
        list.standardError = FileHandle.nullDevice
        try create.run()
        try list.run()
        let read = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var text = ""
        Thread.detachNewThread {
            text = String(decoding: listed.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            read.signal()
        }
        var failure: Error?
        while let chunk = try? created.fileHandleForReading.read(upToCount: 1 << 20), !chunk.isEmpty {
            do {
                try to.write(contentsOf: chunk)
                try listIn.fileHandleForWriting.write(contentsOf: chunk)
            } catch {
                failure = error
                create.terminate()
                break
            }
        }
        try? listIn.fileHandleForWriting.close()
        create.waitUntilExit()
        list.waitUntilExit()
        if let failure { throw failure }
        guard create.terminationStatus == 0 else { throw CatflapError("Xcode: tar ended with \(create.terminationStatus)") }
        read.wait()
        return Set(text.split(separator: "\n").map(String.init))
    }
}
