import Foundation
import os

/// The scale sets this Mac created, by organization and name: the only ones
/// Catflap deletes. Not in the settings: those are the owner's, and this is
/// derived. With no file, kept in memory only. One instance per process, so
/// its schedulers do not overwrite each other's entries.
public final class ScaleSetMemory: Sendable {
    private let file: URL?
    private let ids: OSAllocatedUnfairLock<[String: Int]>

    /// A missing or unreadable file reads as empty: no set is then deleted.
    public init(file: URL?) {
        self.file = file
        let saved = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) }
        ids = OSAllocatedUnfairLock(initialState: saved ?? [:])
    }

    /// `Application Support/Catflap/scale-sets.json`, beside the settings.
    public static func inContainer() -> ScaleSetMemory {
        ScaleSetMemory(file: URL.applicationSupportDirectory.appending(path: "Catflap/scale-sets.json"))
    }

    /// Two entries with one key in different groups would delete each other's sets, so Settings refuses them.
    static func key(organization: String, name: String) -> String { "\(organization)/\(name)".lowercased() }

    private static func key(_ t: GitHubTarget) -> String { key(organization: t.organization, name: t.name) }

    func id(for target: GitHubTarget) -> Int? { ids.withLock { $0[Self.key(target)] } }

    /// Nil forgets the set. Written under the lock, so two schedulers' writes
    /// land in order. Called only when a set is created, adopted or deleted.
    func remember(_ id: Int?, for target: GitHubTarget) throws {
        let key = Self.key(target)
        try ids.withLock { [file] ids in
            ids[key] = id
            guard let file else { return }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(ids).write(to: file, options: .atomic)
        }
    }
}
