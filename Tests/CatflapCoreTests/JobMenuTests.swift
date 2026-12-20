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

/// A click on a job row only opens or folds its details (issue 55); Stop Job is the one way to stop a job (issue 48).
@MainActor @Suite struct JobMenuTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    func row(
        label: String = "repo · build", startedAt: Date? = nil, jobLimit: Duration = .seconds(30 * 60),
        used: MenuModel.Used? = nil
    ) -> MenuModel.VMRow {
        let vm = Dispatcher<ContinuousClock>.VM(
            id: UUID(), label: label, startedAt: startedAt, cpus: 4, memoryGiB: 8, jobLimit: jobLimit)
        let m = MenuModel(
            state: Dispatcher<ContinuousClock>.State(vms: [vm]), running: true, check: .passed, checkLines: [],
            settings: Settings(image: "a", command: ["b"]), startsAtLogin: false, used: used.map { [vm.id: $0] } ?? [:],
            now: now)
        return m.vms[0]
    }

    @Test func aRunningJobsDetailsShowItsNameStateTimeLimitAndUse() {
        let r = row(
            startedAt: now.addingTimeInterval(-192), jobLimit: .seconds(30 * 60),
            used: .init(cores: 1.5, memoryBytes: 1 << 29))
        #expect(
            r.details == [
                "repo · build", "Running 3m 12s", "Time limit in 26m 48s", "CPU 1.5 of 4 cores", "Memory 0.5 of 8 GB",
            ])
        let menu = JobMenu(r.id, hasLog: true) { _ in }
        #expect(menu.items.map(\.title) == ["Show Log", "Stop Job"])
        #expect(menu.items.map(\.isEnabled) == [true, true])
    }

    /// Issue 53: the name is cut, never the ref; a long branch is cut in the middle.
    @Test func aLongJobNameIsCutAndItsRefStillShows() {
        let branch = "feature/rework-the-whole-cleanup"
        let vm = Dispatcher<ContinuousClock>.VM(
            id: UUID(),
            job: JobLabel(
                repository: "acme/app", name: String(repeating: "x", count: 200), ref: branch, run: "Run 20000000078"
            ).cleaned,
            startedAt: now, cpus: 4, memoryGiB: 8)
        let m = MenuModel(
            state: Dispatcher<ContinuousClock>.State(vms: [vm]), running: true, check: .passed, checkLines: [],
            settings: Settings(image: "a", command: ["b"]), startsAtLogin: false, now: now)
        let r = m.vms[0]
        #expect(r.label.count == Offer.maxLabel && r.label.hasPrefix("app: xx"))
        #expect(r.ref == "feature/r…-cleanup")
        #expect(Array(r.details[2...3]) == [branch, "Run 20000000078"])

        let font = NSFont.menuFont(ofSize: 13)
        let label = RowView.width(r.label, font)
        for shown in ["PR 2903", "main"] {
            let ref = RowView.width(shown, font)
            let fit = RowView.fit(label: label, ref: ref, maxWidth: RowView.runningLabelWidth)
            #expect(fit.ref == ref)
            #expect(fit.label > 0 && fit.label < label)
            #expect(fit.label + RowView.refGap + fit.ref <= RowView.runningLabelWidth)
        }
        // Issue 55: a usual name and pull request show whole on a running row.
        let name = RowView.width("app: test", font), pr = RowView.width("PR 2903", font)
        #expect(
            RowView.fit(label: name, ref: pr, maxWidth: RowView.runningLabelWidth) == (name, pr),
            "\(name) + \(pr) in \(RowView.runningLabelWidth)")
        // Wider than a running row's room: the ref alone stays on the line.
        let wide = RowView.fit(label: label, ref: RowView.width(r.ref ?? "", font), maxWidth: RowView.runningLabelWidth)
        #expect(wide.ref <= RowView.runningLabelWidth)
    }

    @Test func aStartingJobHasNoRunTimeOrTimeLimitAndShowsWhatItWasGiven() {
        #expect(row().details == ["repo · build", "Starting", "CPU 4 cores", "Memory 8 GB"])
    }

    @Test func aTimeLimitThatPassedReadsZero() {
        #expect(row(startedAt: now.addingTimeInterval(-90), jobLimit: .seconds(60)).details[2] == "Time limit in 0s")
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

    /// Issue 55: the details open below the row, inside the open menu.
    @Test func aClickOpensAJobsDetailsBelowItAndASecondFoldsThem() throws {
        let vms = ["a", "b"].map {
            Dispatcher<ContinuousClock>.VM(
                id: UUID(), job: JobLabel(repository: "acme/app", name: $0, ref: "main", run: "Run 7"),
                startedAt: now.addingTimeInterval(-60), cpus: 4, memoryGiB: 8, jobLimit: .seconds(30 * 60))
        }
        let model = MenuModel(
            state: Dispatcher<ContinuousClock>.State(vms: vms), running: true, check: .passed, checkLines: [],
            settings: Settings(image: "a", command: ["b"]), startsAtLogin: false, now: now)
        let commands = Commands()
        let status = StatusMenu(model: { model }, logs: { [] }, inStatusBar: false, act: commands.act)
        let menu = status.menu
        func rowItem(_ i: Int) throws -> NSMenuItem {
            try #require(menu.items.first { ($0.view as? RowView)?.row == .vm(model.vms[i]) })
        }
        func detail(_ item: NSMenuItem) -> String? {
            if case .detail(_, _, let line) = (item.view as? RowView)?.row { line } else { nil }
        }
        /// The detail lines right below a job's row.
        func below(_ i: Int) throws -> [String] {
            let start = menu.index(of: try rowItem(i)) + 1
            return menu.items[start...].prefix { detail($0) != nil }.compactMap(detail)
        }
        status.menuWillOpen(menu)
        #expect(try below(0).isEmpty && below(1).isEmpty)

        try click(rowItem(0))
        #expect(
            try below(0) == [
                "acme/app", "a", "main", "Run 7", "Running 1m 00s", "Time limit in 29m 00s", "CPU 4 cores", "Memory 8 GB",
            ])
        #expect(try below(1).isEmpty)
        #expect(menu.items.filter { detail($0) != nil }.allSatisfy { !$0.isEnabled })

        try click(rowItem(1))
        #expect(try below(0) == model.vms[0].details && below(1) == model.vms[1].details, "two rows open at once")

        try click(rowItem(0))
        #expect(try below(0).isEmpty && below(1) == model.vms[1].details)
        #expect(try rowItem(0).submenu?.items.map(\.title) == ["Show Log", "Stop Job"])
        #expect(commands.stopped.isEmpty && commands.logs.isEmpty, "a click stops nothing")

        status.menuDidClose(menu)
        status.menuNeedsUpdate(menu)
        #expect(try below(1).isEmpty, "forgotten when the menu closes")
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
        running.details = ["a", "Running 10s", "Time limit in 29m 50s", "CPU 1 of 4 cores", "Memory 1 of 8 GB"]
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
            let title = r.details[0]
            #expect(title.hasPrefix("repo · build"))
            #expect(title.count == Offer.maxLabel)
            #expect(!title.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format })
            await b.shutDown()
        }
    }
}
