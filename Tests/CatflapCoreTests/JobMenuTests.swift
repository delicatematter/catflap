import AppKit
import Foundation
import Testing

@testable import CatflapCore
@testable import CatflapMenu

@MainActor final class Commands {
    var stopped: [UUID] = []
    var logs: [UUID] = []
    var other = 0

    func act(_ c: StatusMenu.Command) {
        switch c {
        case .stop(let id): stopped.append(id)
        case .logs(let id): logs.append(id)
        default: other += 1
        }
    }
}

/// What choosing an item sends. `performActionForItem` needs a running app.
@MainActor func select(_ menu: NSMenu, _ title: String) {
    let item = menu.items[menu.indexOfItem(withTitle: title)]
    guard item.isEnabled, let action = item.action else { return }
    _ = (item.target as? NSObject)?.perform(action, with: item)
}

@MainActor func click(_ item: NSMenuItem) throws {
    let view = try #require(item.view)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = try #require(
            NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 100, y: 10), modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
    }
}

/// A click on a job row does nothing; Stop Job is the one way to stop a job.
@MainActor @Suite struct JobMenuTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    func row(
        label: String = "repo · build", job: JobLabel? = nil, startedAt: Date? = nil,
        jobLimit: Duration = .seconds(30 * 60), used: MenuModel.Used? = nil, guest: Guest = .linux,
        system: String? = nil, kernel: String? = "6.18.56", macOS: String? = "26.2"
    ) -> MenuModel.VMRow {
        let vm = Dispatcher<ContinuousClock>.VM(
            id: UUID(), job: job ?? JobLabel(name: label), startedAt: startedAt, cpus: 4, memoryGiB: 8,
            jobLimit: jobLimit, guest: guest, system: system)
        let m = MenuModel(
            state: Dispatcher<ContinuousClock>.State(vms: [vm]), running: true, check: .passed, checkLines: [],
            settings: Settings(image: "a", command: ["b"]), startsAtLogin: false, used: used.map { [vm.id: $0] } ?? [:],
            kernel: kernel, macOS: macOS, now: now)
        return m.vms[0]
    }

    func lines(_ r: MenuModel.VMRow) -> [String] { r.details.map { "\($0.key): \($0.value)" } }

    /// A column of short keys says what each line means.
    @Test func aRunningJobsDetailsShowItsRepoRefTaskUsageAndMachine() {
        let r = row(
            job: JobLabel(repository: "acme/app", name: "Swift Tests", ref: "#1245"),
            startedAt: now.addingTimeInterval(-90), jobLimit: .seconds(30 * 60),
            used: .init(cores: 1.5, memoryBytes: 1 << 29), system: "Ubuntu 24.04")
        #expect(
            lines(r) == [
                "repo: acme/app", "ref: #1245", "task: Swift Tests",
                "usage: 1.5/4 cpu & 0.5/8 GB memory", "machine: Ubuntu 24.04, Linux 6.18.56",
            ])
        #expect(r.time == "1m 30s / 30m", "the time is on the row only")
        let menu = JobMenu(r.id, hasLog: true) { _ in }
        #expect(menu.items.map(\.title) == ["Show Log", "Stop Job"])
        #expect(menu.items.map(\.isEnabled) == [true, true])
    }

    /// CPU and memory share one line, each with a meter before its number.
    @Test func cpuAndMemoryShareOneUsageLineEachWithItsMeter() throws {
        let r = row(
            job: JobLabel(repository: "delicatematter/catflap", name: "build", ref: "main"), startedAt: now,
            used: .init(cores: 0.1, memoryBytes: UInt64(4.7 * Double(1 << 30))))
        #expect(r.details.map(\.key) == [.repo, .ref, .task, .usage, .machine])
        #expect(MenuModel.Detail.Key.allCases == [.repo, .ref, .task, .usage, .machine], "no time line")
        let usage = try #require(r.details.first { $0.key == .usage })
        #expect(usage.value == "0.1/4 cpu & 4.7/8 GB memory")
        #expect(usage.amounts.map(\.text) == ["0.1/4 cpu", "4.7/8 GB memory"])
        #expect(abs((usage.amounts[0].fraction ?? 0) - 0.1 / 4) < 1e-9)
        #expect(abs((usage.amounts[1].fraction ?? 0) - 4.7 / 8) < 1e-9)
        #expect(r.details.first == .init(.repo, "delicatematter/catflap"))
    }

    /// The run time ends the row, like `3m 05s / 30m`, with no meter.
    @Test func aRunningRowEndsInItsRunTimeOverItsLimit() {
        #expect(row(startedAt: now.addingTimeInterval(-185)).time == "3m 05s / 30m")
        #expect(row(startedAt: now.addingTimeInterval(-3723), jobLimit: .seconds(6 * 3600)).time == "1h 02m / 6h")
        #expect(row().time == "", "a starting row reads only Starting")
    }

    /// With use moved to the details, the name and ref get that room.
    @Test func aRunningRowGivesTheRoomOfCPUAndMemoryToItsNameAndRef() {
        let font = NSFont.menuFont(ofSize: 13)
        let name = RowView.width("website: static binary (arm64)", font), ref = RowView.width("main", font)
        for time in ["3m 05s / 30m", "29m 59s / 30m"] {
            let room = RowView.runningLabelWidth(time: time)
            #expect(RowView.fit(label: name, ref: ref, maxWidth: room) == (name, ref), "\(name) + \(ref) in \(room)")
        }
    }

    /// The name is cut, never the ref; a long branch is cut in the middle.
    @Test func aLongJobNameIsCutAndItsRefStillShows() {
        let branch = "feature/rework-the-whole-cleanup"
        let vm = Dispatcher<ContinuousClock>.VM(
            id: UUID(),
            job: JobLabel(
                repository: "acme/app", name: String(repeating: "x", count: 200), ref: branch
            ).cleaned,
            startedAt: now, cpus: 4, memoryGiB: 8)
        let m = MenuModel(
            state: Dispatcher<ContinuousClock>.State(vms: [vm]), running: true, check: .passed, checkLines: [],
            settings: Settings(image: "a", command: ["b"]), startsAtLogin: false, now: now)
        let r = m.vms[0]
        #expect(r.label.count == Offer.maxLabel && r.label.hasPrefix("app: xx"))
        #expect(r.ref == "feature/r…-cleanup")
        #expect(r.details.first { $0.key == .ref }?.value == branch, "the details show the whole ref")

        let font = NSFont.menuFont(ofSize: 13)
        let label = RowView.width(r.label, font)
        let room = RowView.runningLabelWidth(time: "3m 05s / 30m")
        for shown in ["#2903", "main"] {
            let ref = RowView.width(shown, font)
            let fit = RowView.fit(label: label, ref: ref, maxWidth: room)
            #expect(fit.ref == ref)
            #expect(fit.label > 0 && fit.label < label)
            #expect(fit.label + RowView.refGap + fit.ref <= room)
        }
        // A usual name and pull request show whole on a running row.
        let name = RowView.width("website: test", font), pr = RowView.width("#2903", font)
        #expect(
            RowView.fit(label: name, ref: pr, maxWidth: room) == (name, pr),
            "\(name) + \(pr) in \(room)")
        // Wider than a running row's room: the ref alone stays on the line.
        let wide = RowView.fit(label: label, ref: RowView.width(r.ref ?? "", font), maxWidth: room)
        #expect(wide.ref <= room)
    }

    /// A line whose value is unknown is left out: this job has no repository or ref.
    @Test func aStartingJobSaysStartingAndLeavesOutWhatItDoesNotKnow() {
        #expect(lines(row()) == ["task: repo · build", "usage: 4 cpu & 8 GB memory", "machine: Linux 6.18.56"])
    }

    @Test(arguments: [
        (Guest.linux, "Debian GNU/Linux 12", "6.18.56", "Debian GNU/Linux 12, Linux 6.18.56"),
        (.linux, nil, "6.18.56", "Linux 6.18.56"),
        (.linux, nil, nil, "Linux"),
        (.macOS, nil, "6.18.56", "macOS 26.2"),
        (.macOSGPU, nil, nil, "macOS 26.2 +graphics"),
    ] as [(Guest, String?, String?, String)])
    func theMachineNamesTheGuestsSystem(guest: Guest, system: String?, kernel: String?, shown: String) {
        #expect(row(startedAt: now, guest: guest, system: system, kernel: kernel).details.last == .init(.machine, shown))
    }

    @Test func theKernelVersionIsReadFromTheInfoPlistOnlyIfItLooksLikeOne() {
        #expect(Supervisor.kernelVersion("6.18.56") == "6.18.56")
        for bad: Any? in [nil, 6, "", "6.18 x", "\u{1b}[31m6", String(repeating: "6", count: 65)] {
            #expect(Supervisor.kernelVersion(bad) == nil)
        }
    }

    @Test func aMacOSWhoseVersionIsUnknownSaysMacOS() {
        #expect(row(startedAt: now, guest: .macOSGPU, macOS: nil).details.last?.value == "macOS +graphics")
    }

    @Test(arguments: [(30 * 60, "30m"), (90 * 60, "1h 30m"), (6 * 3600, "6h"), (61, "1m 1s"), (0, "0s")])
    func theTimeLimitIsShownInWholeUnits(seconds: Int, shown: String) {
        #expect(MenuModel.duration(Double(seconds), whole: true) == shown)
    }

    @Test func aJobPastItsLimitShowsItsWholeRunTime() {
        #expect(row(startedAt: now.addingTimeInterval(-90), jobLimit: .seconds(60)).time == "1m 30s / 1m")
    }

    @Test func clickingAJobRowStopsNothingAndOnlyHasASubmenu() throws {
        let commands = Commands()
        let r = row(startedAt: now)
        let item = StatusMenu.item(.vm(r), logged: [], act: commands.act)
        // Choosing the row sends AppKit's own action to its submenu, which opens it.
        #expect(item.target === item.submenu)
        #expect(item.action.map(NSStringFromSelector) == "submenuAction:")
        #expect(item.isEnabled)
        #expect(item.view?.subviews.isEmpty == true, "no button inside the row")
        #expect((item.submenu as? JobMenu)?.id == r.id)
        try click(item)
        #expect(commands.stopped.isEmpty && commands.logs.isEmpty && commands.other == 0)
    }

    /// An active row is always expanded. Queued jobs and bases stay one line.
    @Test func everyStartingOrRunningJobShowsItsDetailsBelowItWithNoClick() throws {
        let vms = ["a", "b"].enumerated().map { i, name in
            Dispatcher<ContinuousClock>.VM(
                id: UUID(), job: JobLabel(repository: "acme/app", name: name, ref: "main"),
                startedAt: i == 0 ? now.addingTimeInterval(-60) : nil, cpus: 4, memoryGiB: 8,
                jobLimit: .seconds(30 * 60), guest: i == 0 ? .linux : .macOSGPU)
        }
        let model = MenuModel(
            state: Dispatcher<ContinuousClock>.State(vms: vms, queued: [.init(id: UUID(), label: "q")]), running: true,
            check: .passed, checkLines: [], settings: Settings(image: "a", command: ["b"]), startsAtLogin: false,
            kernel: "6.18.56", macOS: "26.2", now: now)
        let commands = Commands()
        let status = StatusMenu(model: { model }, logs: { [] }, inStatusBar: false, act: commands.act)
        let menu = status.menu
        func rowItem(_ i: Int) throws -> NSMenuItem {
            try #require(menu.items.first { ($0.view as? RowView)?.row == .vm(model.vms[i]) })
        }
        func detail(_ item: NSMenuItem) -> String? {
            if case .detail(_, let d, _) = (item.view as? RowView)?.row { "\(d.key): \(d.value)" } else { nil }
        }
        /// The detail lines right below a row.
        func below(_ i: Int) throws -> [String] {
            let start = menu.index(of: try rowItem(i)) + 1
            return menu.items[start...].prefix { detail($0) != nil }.compactMap(detail)
        }
        let running = [
            "repo: acme/app", "ref: main", "task: a", "usage: 4 cpu & 8 GB memory", "machine: Linux 6.18.56",
        ]
        let starting = [
            "repo: acme/app", "ref: main", "task: b", "usage: 4 cpu & 8 GB memory", "machine: macOS 26.2 +graphics",
        ]
        #expect(try below(0) == running && below(1) == starting && below(2).isEmpty, "shown before the menu opens")
        status.menuWillOpen(menu)
        #expect(try below(0) == running && below(1) == starting)
        #expect(menu.items.filter { detail($0) != nil }.allSatisfy { !$0.isEnabled })

        try click(rowItem(0))
        #expect(try below(0) == running, "a click folds nothing")
        #expect(try rowItem(0).submenu?.items.map(\.title) == ["Show Log", "Stop Job"])
        #expect(commands.stopped.isEmpty && commands.logs.isEmpty && commands.other == 1, "only the menu's opening")

        status.menuDidClose(menu)
        status.menuNeedsUpdate(menu)
        #expect(try below(0) == running && below(1) == starting, "still shown after the menu closes")
    }

    @Test func aQueuedJobHasNoSubmenu() throws {
        let queued = MenuModel(
            state: Dispatcher<ContinuousClock>.State(queued: [.init(id: UUID(), label: "q")]), running: true, check: .passed, checkLines: [],
            settings: Settings(image: "a", command: ["b"]), startsAtLogin: false, now: now
        ).vms[0]
        #expect(queued.details.isEmpty)
        let item = StatusMenu.item(.vm(queued), logged: [], act: { _ in })
        #expect(item.submenu == nil && !item.isEnabled)
    }

    @Test func showLogOpensThisJobsLogAndIsOffUntilItHasOne() {
        let commands = Commands()
        let r = row(startedAt: now)
        let menu = JobMenu(r.id, hasLog: false, act: commands.act)
        #expect(!menu.items[menu.indexOfItem(withTitle: "Show Log")].isEnabled)
        menu.update(hasLog: true)
        select(menu, "Show Log")
        #expect(commands.logs == [r.id] && commands.stopped.isEmpty)
    }

    @Test func stopJobStopsItsJobOnce() {
        let commands = Commands()
        let r = row(startedAt: now)
        let menu = JobMenu(r.id, hasLog: true, act: commands.act)
        select(menu, "Stop Job")
        #expect(commands.stopped == [r.id])
        #expect(!menu.items[menu.indexOfItem(withTitle: "Stop Job")].isEnabled)
        select(menu, "Stop Job")
        menu.update(hasLog: true)
        select(menu, "Stop Job")
        #expect(commands.stopped == [r.id], "a job is stopped once")
    }

    @Test func aJobWhoseRowWentStopsNothing() {
        let commands = Commands()
        let menu = JobMenu(row(startedAt: now).id, hasLog: true, act: commands.act)
        menu.end()
        #expect(menu.items.allSatisfy { !$0.isEnabled })
        select(menu, "Stop Job")
        select(menu, "Show Log")
        #expect(commands.stopped.isEmpty && commands.logs.isEmpty)
    }

}

/// The rows a menu reconciles, built as `StatusMenu` builds them.
@MainActor extension JobMenuTests {
    func entries(_ rows: [MenuModel.VMRow]) -> [StatusMenu.Entry] {
        [.separator] + rows.map { .row(.vm($0)) } + [.separator]
    }

    func reconcile(_ menu: NSMenu, from old: [StatusMenu.Entry], to new: [StatusMenu.Entry], _ commands: Commands) {
        StatusMenu.reconcile(menu, from: StatusMenu.keys(old), to: new) { entry in
            switch entry {
            case .row(let r): StatusMenu.item(r, logged: [], act: commands.act)
            default: .separator()
            }
        }
    }

    @Test func aJobStaysOpenWhileAnotherJobStartsOrEnds() {
        let commands = Commands()
        let a = row(label: "a", startedAt: now)
        let b = row(label: "b", startedAt: now)
        let menu = NSMenu()
        var shown = entries([a])
        reconcile(menu, from: [], to: shown, commands)
        let item = menu.items[1]
        let sub = item.submenu
        let stop = sub?.items.last

        var next = entries([a, b])
        reconcile(menu, from: shown, to: next, commands)
        shown = next
        #expect(menu.items.count == 4 && menu.items[1] === item && item.submenu === sub && sub?.items.last === stop)
        #expect((menu.items[2].submenu as? JobMenu)?.id == b.id)

        next = entries([a])
        reconcile(menu, from: shown, to: next, commands)
        #expect(menu.items.count == 3 && menu.items[1] === item && item.submenu === sub && sub?.items.last === stop)
        select(sub!, "Stop Job")
        #expect(commands.stopped == [a.id])
    }

    @Test func aJobThatLeavesIsEndedAndItsItemRemoved() {
        let commands = Commands()
        let a = row(label: "a", startedAt: now)
        let b = row(label: "b", startedAt: now)
        let menu = NSMenu()
        let both = entries([a, b])
        reconcile(menu, from: [], to: both, commands)
        let sub = menu.items[1].submenu
        reconcile(menu, from: both, to: entries([b]), commands)
        #expect(menu.items.count == 3 && (menu.items[1].submenu as? JobMenu)?.id == b.id)
        select(sub!, "Stop Job")
        #expect(commands.stopped.isEmpty)
    }

    @Test func aJobGoingFromStartingToRunningKeepsItsSubmenuAndStopJob() {
        let commands = Commands()
        let starting = row(label: "a")
        var running = starting
        running.word = nil
        running.time = "10s / 30m"
        running.details = [.init(.task, "a"), .init(.machine, "Linux")]
        let menu = NSMenu()
        reconcile(menu, from: [], to: entries([starting]), commands)
        let item = menu.items[1]
        let sub = item.submenu as? JobMenu
        let stop = sub?.items.last
        reconcile(menu, from: entries([starting]), to: entries([running]), commands)
        #expect(menu.items[1] === item && item.submenu === sub && sub?.items.last === stop)
        select(sub!, "Stop Job")
        #expect(commands.stopped == [starting.id])
        sub?.update(hasLog: true)
        #expect(stop?.isEnabled == false, "a stopped job stays stopped")
    }
}

extension VMSuites {
    @MainActor @Suite struct JobMenuBarTests {
        @Test func stopJobStopsExactlyItsJobAndAnnouncesItStopped() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            b.scheduler.add("1", label: "repo · build")
            b.scheduler.add("2", label: "repo · test")
            try await until { b.model().vms.count == 2 && b.model().vms.allSatisfy { $0.word == nil } }
            let test = try #require(b.model().vms.first { $0.label == "repo · test" })
            let menu = JobMenu(test.id, hasLog: false) { if case .stop(let id) = $0 { b.bar.stop(id) } }
            select(menu, "Stop Job")
            try await until { b.model().vms.count == 1 }
            #expect(b.model().vms.map(\.label) == ["repo · build"])
            #expect(b.scheduler.ending("2") == .stopped && b.scheduler.ending("1") == nil)
            try await until { b.notifier.posted.contains { $0.hasPrefix("repo · test stopped") } }
            await b.shutDown()
        }

        @Test func aLabelFromTheSchedulerIsCleanedAndBoundedInItsDetails() async throws {
            let b = try Bar()
            b.checks.add(.fake(passing: true))
            b.bar.start()
            try await until { b.made.count == 1 }
            let raw = "repo\u{202E}\u{0007}\n · build" + String(repeating: "x", count: 200)
            b.scheduler.add("1", label: raw)
            try await until { b.model().vms.first?.stoppable == true }
            let r = b.model().vms[0]
            let title = try #require(r.details.first { $0.key == .task }?.value)
            #expect(title.hasPrefix("repo · build"))
            #expect(title.count == Offer.maxLabel)
            #expect(!title.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format })
            await b.shutDown()
        }
    }
}
