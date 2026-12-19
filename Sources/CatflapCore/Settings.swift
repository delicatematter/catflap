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

    public init(
        image: String, setup: String? = nil, command: [String], cpus: Int = 4, memoryGiB: Int = 8,
        diskGiB: Int = 32, maxVMs: Int = 1, jobLimit: Duration = Settings.defaultJobLimit,
        startLimit: Duration = Settings.defaultStartLimit, schedulers: [SchedulerSettings] = []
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
            schedulers: file.schedulers ?? [])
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
            "startLimitMinutes", "schedulers",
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

        private enum Keys: String, CodingKey {
            case image, setup, command, cpus, memoryGiB, diskGiB, maxVMs, jobLimitMinutes, startLimitMinutes, schedulers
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

    private enum Keys: String, CodingKey { case kind, options }

    public init(from decoder: any Decoder) throws {
        try refuseUnknownKeys(decoder, ["kind", "options"])
        let c = try decoder.container(keyedBy: Keys.self)
        kind = try c.decode(String.self, forKey: .kind)
        options = try c.decodeIfPresent([String: String].self, forKey: .options) ?? [:]
    }
}
