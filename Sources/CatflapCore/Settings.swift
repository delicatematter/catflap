import CatflapShared
import Foundation

/// What `catflap serve` runs, from a JSON file. Settings, never a scheduler,
/// set what a VM gets. The file holds no secret.
public struct Settings: Sendable, Equatable {
    public static let defaultJobLimit: Duration = .seconds(30 * 60)
    public static let defaultStartLimit: Duration = .seconds(5 * 60)

    public var image: String
    /// The name of one of the app's setup scripts.
    public var setup: String?
    /// What the VM runs, with the offer in `CATFLAP_OFFER`.
    public var command: [String]
    public var cpus: Int
    public var memoryGiB: Int
    public var diskGiB: Int
    /// The most VMs at once.
    public var maxVMs: Int
    /// From VM start, on Catflap's clock.
    public var jobLimit: Duration
    /// From VM start, until the scheduler says the job started.
    public var startLimit: Duration
    public var schedulers: [SchedulerSettings]
    /// Notifications when a job starts and ends. A file without the field reads as on.
    public var notifications: Bool
    /// The macOS base is built and kept. Off out of the box, and in a file without the field.
    public var macOS: Bool
    /// The runner `<name>-macos-gpu` runs, only while `macOS` is on.
    public var macOSGPU: Bool
    /// The macOS base holds a copy of the Mac's Xcode.
    public var macOSXcode: Bool

    public init(
        image: String, setup: String? = nil, command: [String], cpus: Int = 4, memoryGiB: Int = 8,
        diskGiB: Int = 32, maxVMs: Int = 1, jobLimit: Duration = Settings.defaultJobLimit,
        startLimit: Duration = Settings.defaultStartLimit, schedulers: [SchedulerSettings] = [],
        notifications: Bool = true, macOS: Bool = false, macOSGPU: Bool = false,
        macOSXcode: Bool = false
    ) {
        self.image = image
        self.setup = setup
        self.command = command
        self.cpus = cpus
        self.memoryGiB = memoryGiB
        self.diskGiB = diskGiB
        self.maxVMs = maxVMs
        self.jobLimit = jobLimit
        self.startLimit = startLimit
        self.schedulers = schedulers
        self.notifications = notifications
        self.macOS = macOS
        self.macOSGPU = macOSGPU
        self.macOSXcode = macOSXcode
    }

    public static func load(_ url: URL) throws -> Settings {
        let data: Data
        do { data = try Data(contentsOf: url) } catch let e as CocoaError {
            let name = url.lastPathComponent
            switch e.code {
            case .fileReadNoSuchFile: throw CatflapError("no settings file \(name)")
            // The App Sandbox reads only files in the app's own container.
            case .fileReadNoPermission:
                throw CatflapError("cannot read \(name): the sandbox reads only its own container; use --config - with the file on stdin")
            default: throw CatflapError("cannot read \(name)")
            }
        }
        return try parse(data)
    }

    /// Each number's range. A limit is in minutes.
    static let ranges: [String: ClosedRange<Int>] = [
        "cpus": 1...64, "memoryGiB": 1...512, "diskGiB": 1...2048, "maxVMs": 1...16,
        "jobLimitMinutes": 1...1440, "startLimitMinutes": 1...1440,
    ]

    public static func parse(_ data: Data) throws -> Settings {
        let file: File
        do { file = try JSONDecoder().decode(File.self, from: data) } catch let e as CatflapError { throw e } catch {
            throw CatflapError("bad settings: \(error)")
        }
        for (key, value) in [
            ("cpus", file.cpus), ("memoryGiB", file.memoryGiB), ("diskGiB", file.diskGiB), ("maxVMs", file.maxVMs),
            ("jobLimitMinutes", file.jobLimitMinutes), ("startLimitMinutes", file.startLimitMinutes),
        ] {
            if let value, let range = ranges[key], !range.contains(value) {
                throw CatflapError("settings: \(key) must be \(range.lowerBound) to \(range.upperBound)")
            }
        }
        let settings = Settings(
            image: file.image, setup: file.setup, command: file.command, cpus: file.cpus ?? 4,
            memoryGiB: file.memoryGiB ?? 8, diskGiB: file.diskGiB ?? 32, maxVMs: file.maxVMs ?? 1,
            jobLimit: file.jobLimitMinutes.map { .seconds($0 * 60) } ?? defaultJobLimit,
            startLimit: file.startLimitMinutes.map { .seconds($0 * 60) } ?? defaultStartLimit,
            schedulers: file.schedulers ?? [], notifications: file.notifications ?? true, macOS: file.macOS ?? false,
            macOSGPU: file.macOSGPU ?? false, macOSXcode: file.macOSXcode ?? false)
        try settings.validate()
        return settings
    }

    func validate() throws {
        try validateImage(image)
        guard !command.isEmpty else { throw CatflapError("settings: no command") }
        for (name, n) in [("cpus", cpus), ("memoryGiB", memoryGiB), ("diskGiB", diskGiB), ("maxVMs", maxVMs)]
        where n < 1 {
            throw CatflapError("settings: \(name) must be at least 1")
        }
        guard jobLimit > .zero, startLimit > .zero else { throw CatflapError("settings: limits must be positive") }
    }

    private struct File: Decodable {
        static let keys: Set<String> = [
            "image", "setup", "command", "cpus", "memoryGiB", "diskGiB", "maxVMs", "jobLimitMinutes",
            "startLimitMinutes", "schedulers", "notifications", "macOS", "macOSGPU", "macOSXcode",
        ]

        var image: String
        var setup: String?
        var command: [String]
        var cpus: Int?
        var memoryGiB: Int?
        var diskGiB: Int?
        var maxVMs: Int?
        var jobLimitMinutes: Int?
        var startLimitMinutes: Int?
        var schedulers: [SchedulerSettings]?
        var notifications: Bool?
        var macOS: Bool?
        var macOSGPU: Bool?
        var macOSXcode: Bool?

        private enum Keys: String, CodingKey {
            case image, setup, command, cpus, memoryGiB, diskGiB, maxVMs, jobLimitMinutes, startLimitMinutes, schedulers, notifications
            case macOS, macOSGPU, macOSXcode
        }

        init(from decoder: any Decoder) throws {
            try refuseUnknownKeys(decoder, Self.keys)
            let c = try decoder.container(keyedBy: Keys.self)
            image = try c.decode(String.self, forKey: .image)
            setup = try c.decodeIfPresent(String.self, forKey: .setup)
            command = try c.decode([String].self, forKey: .command)
            cpus = try c.decodeIfPresent(Int.self, forKey: .cpus)
            memoryGiB = try c.decodeIfPresent(Int.self, forKey: .memoryGiB)
            diskGiB = try c.decodeIfPresent(Int.self, forKey: .diskGiB)
            maxVMs = try c.decodeIfPresent(Int.self, forKey: .maxVMs)
            jobLimitMinutes = try c.decodeIfPresent(Int.self, forKey: .jobLimitMinutes)
            startLimitMinutes = try c.decodeIfPresent(Int.self, forKey: .startLimitMinutes)
            schedulers = try c.decodeIfPresent([SchedulerSettings].self, forKey: .schedulers)
            notifications = try c.decodeIfPresent(Bool.self, forKey: .notifications)
            macOS = try c.decodeIfPresent(Bool.self, forKey: .macOS)
            macOSGPU = try c.decodeIfPresent(Bool.self, forKey: .macOSGPU)
            macOSXcode = try c.decodeIfPresent(Bool.self, forKey: .macOSXcode)
        }
    }
}

private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// A typo must not silently take a default.
private func refuseUnknownKeys(_ decoder: any Decoder, _ known: Set<String>) throws {
    let all = try decoder.container(keyedBy: AnyKey.self).allKeys.map(\.stringValue)
    if let unknown = all.filter({ !known.contains($0) }).sorted().first {
        throw CatflapError("settings: unknown key \(Offer.cleanLabel(unknown))")
    }
}

/// One configured scheduler: its kind, and its own options as plain strings.
public struct SchedulerSettings: Sendable, Equatable, Decodable {
    public var kind: String
    public var options: [String: String]

    public init(kind: String, options: [String: String] = [:]) {
        self.kind = kind
        self.options = options
    }

    /// How the menu names the entry: its organization, or its kind.
    public var entryName: String { Offer.cleanLabel(options["organization"] ?? kind) }

    private enum Keys: String, CodingKey { case kind, options }

    public init(from decoder: any Decoder) throws {
        try refuseUnknownKeys(decoder, ["kind", "options"])
        let c = try decoder.container(keyedBy: Keys.self)
        kind = try c.decode(String.self, forKey: .kind)
        options = try c.decodeIfPresent([String: String].self, forKey: .options) ?? [:]
    }
}

extension Settings {
    /// What the app runs with no settings file: the GitHub Actions runner image, and no scheduler yet.
    public static let standard = Settings(
        image: "ghcr.io/actions/actions-runner:latest", setup: "actions-runner",
        command: ["/usr/local/bin/catflap-with-docker", "/home/runner/run.sh"])

    /// The JSON `parse` reads, with every key.
    public func json() -> Data {
        var file: [String: Any] = [
            "image": image, "command": command, "cpus": cpus, "memoryGiB": memoryGiB, "diskGiB": diskGiB,
            "maxVMs": maxVMs, "jobLimitMinutes": Int(jobLimit.components.seconds / 60),
            "startLimitMinutes": Int(startLimit.components.seconds / 60),
            "schedulers": schedulers.map { ["kind": $0.kind, "options": $0.options] },
            "notifications": notifications, "macOS": macOS, "macOSGPU": macOSGPU, "macOSXcode": macOSXcode,
        ]
        if let setup { file["setup"] = setup }
        // Every value is a string, a number or a list or map of those, so this cannot throw.
        return (try? JSONSerialization.data(
            withJSONObject: file, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}

/// The app's settings, as JSON in its own container.
public struct SettingsFile: Sendable {
    public var url: URL

    public init(url: URL) { self.url = url }

    /// `Application Support/Catflap/settings.json`, inside the sandbox container.
    public static func inContainer() -> SettingsFile {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return SettingsFile(url: support.appending(path: "Catflap/settings.json"))
    }

    /// `Settings.standard` if there is no file.
    public func load() throws -> Settings {
        guard FileManager.default.fileExists(atPath: url.path) else { return .standard }
        return try Settings.load(url)
    }

    public func save(_ settings: Settings) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try settings.json().write(to: url, options: .atomic)
    }
}

/// What the Settings window edits: the GitHub schedulers and the caps. The
/// image, setup script, command and other schedulers' kinds stay as they are.
/// The Token row. A stored token shows as a stand-in that is never the token
/// nor its length. Focus clears the stand-in for typing; leaving it empty
/// brings it back.
public struct TokenField: Sendable, Equatable {
    public static let standIn = String(repeating: "\u{2022}", count: 12)

    /// Turns true in an open window once a slow keychain read answers.
    public var stored: Bool
    private var typing: String?

    public init(stored: Bool) { self.stored = stored }

    /// What the secure field shows and edits.
    public var text: String {
        get { typing ?? (stored ? Self.standIn : "") }
        set { typing = newValue }
    }

    /// What Save would store; empty keeps the stored token.
    public var typed: String { typing ?? "" }

    public mutating func focus() {
        if typing == nil { typing = "" }
    }

    public mutating func blur() {
        if typing == "" { typing = nil }
    }
}

public struct SettingsForm: Sendable, Equatable {
    public struct GitHub: Sendable, Equatable, Identifiable {
        /// A new entry's runs-on label, as a workflow reads `runs-on: catflap`.
        public static let defaultName = "catflap"

        public var id = UUID()
        public var organization: String
        public var name: String

        public init(organization: String = "", name: String = defaultName) {
            self.organization = organization
            self.name = name
        }
    }

    public var github: [GitHub]
    public var cpus: Int
    public var memoryGiB: Int
    public var diskGiB: Int
    public var maxVMs: Int
    public var jobLimitMinutes: Int
    public var startLimitMinutes: Int
    public var macOS: Bool
    /// Drawn disabled while `macOS` is off.
    public var macOSGPU: Bool
    /// Drawn disabled while `macOS` is off or the Mac has no Xcode.
    public var macOSXcode: Bool
    public var token: TokenField

    /// With no GitHub scheduler the form holds one empty row, so the window
    /// can be typed into at once.
    public init(_ settings: Settings, tokenStored: Bool = false) {
        token = TokenField(stored: tokenStored)
        github = settings.schedulers.filter { $0.kind == "github" }.map {
            GitHub(organization: $0.options["organization"] ?? "", name: $0.options["name"] ?? "")
        }
        if github.isEmpty { github = [GitHub()] }
        cpus = settings.cpus
        memoryGiB = settings.memoryGiB
        diskGiB = settings.diskGiB
        maxVMs = settings.maxVMs
        jobLimitMinutes = Int(settings.jobLimit.components.seconds / 60)
        startLimitMinutes = Int(settings.startLimit.components.seconds / 60)
        macOS = settings.macOS
        macOSGPU = settings.macOSGPU
        macOSXcode = settings.macOSXcode
    }

    /// Adds a new entry after the last and returns its id.
    @discardableResult public mutating func add() -> UUID {
        let new = GitHub()
        github.append(new)
        return new.id
    }

    /// Removes the last entry. The window always shows at least one.
    public mutating func removeLast() {
        if canRemove { github.removeLast() }
    }

    public var canRemove: Bool { github.count > 1 }

    /// The runner name a workflow's `runs-on` gives for `guest`: the first
    /// entry's, with the guest's suffix.
    public func runnerName(_ guest: Guest) -> String {
        let name = github.first?.name.trimmingCharacters(in: .whitespaces) ?? ""
        return (name.isEmpty ? GitHub.defaultName : name) + guest.suffix
    }

    /// The entries with more than the default, trimmed: what a save would keep.
    var entries: [[String]] {
        github.map { [$0.organization, $0.name].map { $0.trimmingCharacters(in: .whitespaces) } }
            .filter { $0 != ["", ""] && $0 != ["", GitHub.defaultName] }
    }

    private var caps: [(String, Int)] {
        [
            ("cpus", cpus), ("memoryGiB", memoryGiB), ("diskGiB", diskGiB), ("maxVMs", maxVMs),
            ("jobLimitMinutes", jobLimitMinutes), ("startLimitMinutes", startLimitMinutes),
        ]
    }

    /// Every kept entry has a valid organization and name, and every cap is
    /// in its range.
    public var isComplete: Bool {
        entries.allSatisfy { GitHubTarget.isOrganization($0[0]) && GitHubTarget.isName($0[1]) } && caps.allSatisfy { Settings.ranges[$0.0]?.contains($0.1) ?? false }
    }

    /// A save would change something: an entry, a cap, macOS or a typed token.
    public func differs(from saved: Settings) -> Bool {
        let s = SettingsForm(saved)
        return !token.typed.isEmpty || entries != s.entries || caps.map(\.1) != s.caps.map(\.1) || macOS != s.macOS
            || macOSGPU != s.macOSGPU || macOSXcode != s.macOSXcode
    }

    /// `base` with this form's values, checked as `catflap serve` checks a
    /// file. The GitHub schedulers go after any others; an entry with only the
    /// default is dropped.
    public func settings(over base: Settings) throws -> Settings {
        var s = base
        s.cpus = cpus
        s.memoryGiB = memoryGiB
        s.diskGiB = diskGiB
        s.maxVMs = maxVMs
        s.jobLimit = .seconds(jobLimitMinutes * 60)
        s.startLimit = .seconds(startLimitMinutes * 60)
        s.macOS = macOS
        s.macOSGPU = macOSGPU
        s.macOSXcode = macOSXcode
        let github = try entries.map { e in
            let options = ["organization": e[0], "name": e[1]]
            _ = try GitHubTarget(options: options)
            return SchedulerSettings(kind: "github", options: options)
        }
        s.schedulers = base.schedulers.filter { $0.kind != "github" } + github
        return try Settings.parse(s.json())
    }
}
