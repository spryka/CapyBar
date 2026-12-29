import CapyBarCore
import Foundation

private let agent = TrackedApplications.indicatorID
private let own = "app.capybar.CapyBar"

@MainActor
private final class FakeActivities: LiveActivityStore {
    var isWritable = true
    var hidden: [String]? = []
    var recent: Set<String> = []
    /// macOS drops the write and says nothing.
    var dropsWrites = false
    var writes = 0
    var beforeWrite: (() -> Void)?

    func read() -> (hidden: Set<String>, recent: Set<String>)? { hidden.map { (Set($0), recent) } }
    func setHidden(_ clients: Set<String>, _ hide: Bool) -> Bool {
        guard !clients.isEmpty else { return true }
        beforeWrite?()
        writes += 1
        guard !dropsWrites, let now = hidden else { return false }
        hidden = now.filter { !clients.contains($0) } + (hide ? clients.sorted() : [])
        return true
    }
}

@MainActor
private final class FakeWatch: IndicatorWatching {
    private(set) var starts = 0
    private(set) var isOn = false
    private var onEvent: (@MainActor (IndicatorEvent) -> Void)?

    func start(_ onEvent: @escaping @MainActor (IndicatorEvent) -> Void) {
        starts += 1
        isOn = true
        self.onEvent = onEvent
    }
    func stop() {
        isOn = false
        onEvent = nil
    }
    func send(_ events: IndicatorEvent...) { events.forEach { onEvent?($0) } }
}

/// A hider on fakes, with every value the entry was switched to.
@MainActor
private final class Rig {
    let list = FakeAllowListStore(rawList([(bundleKey("com.a"), listEntry(true))]))
    let activities = FakeActivities()
    let watch = FakeWatch()
    let clock = ManualClock()
    let prefs: Preferences
    let hider: IndicatorHider
    var entry: [Bool] = []

    init(_ prefs: Preferences) {
        self.prefs = prefs
        hider = IndicatorHider(
            list: list, activities: activities, watch: watch, prefs: prefs, ownBundleID: own, scheduler: clock)
        list.onWrite = { [weak self] data in
            guard let list = decoded(data), let state = TrackedApplications.state(of: agent, in: list.entries) else {
                return
            }
            self?.entry.append(state)
        }
    }

    /// Running, and the screen was locked since: no icon, the entry on.
    func startLocked() {
        hider.update(wanted: true)
        watch.send(.ready)
        clock.advance(by: .seconds(5))
        watch.send(.removed)
        entry = []
    }
}

@MainActor
func indicatorTests() {
    indicatorLogTests()
    indicatorStateTests()
    indicatorIconTests()
    indicatorClientTests()
    indicatorRestoreTests()
}

@MainActor
private func indicatorLogTests() {
    section("Access indicator: system log")
    let menuBar = "2026-12-28 22:06:56.567 Df MenuBarAgent[37573:dc6d5] [com.apple.menubar:statusItems] "
    let visual = "2026-12-28 22:06:56.549 Df AXVisualSupportAgent[83475:406c49] [com.apple.accessibility.X:Y] "
    check(IndicatorEvent(line: "Filtering the log data using \"x\"") == .ready, "the stream's first line")
    check(IndicatorEvent(line: visual + "Added the menu extra") == .added, "added")
    check(IndicatorEvent(line: visual + "Removed the menu extra") == .removed, "removed")
    check(
        IndicatorEvent(line: visual + "Showing the Live Activity (reason: live)") == .liveActivity, "Live Activity")
    check(IndicatorEvent(line: visual + "Showing the menu extra (reason: history)") == nil, "about to show: ignored")
    check(
        IndicatorEvent(line: menuBar + "No server elements for status item: Optional(\"\(agent)\")") == .shown, "shown")
    check(IndicatorEvent(line: "") == nil, "empty line")
}

@MainActor
private func indicatorStateTests() {
    section("Access indicator: saved state")
    func usage(_ key: String) -> [String: Any] { ["source": ["identityKey": key], "target": ["identityKey": "x"]] }
    let state: [String: Any] = [
        "usage": [usage("bundle:com.a"), usage("path:/usr/local/bin/tool"), usage("new:shape"), ["other": 1]],
        "clients": [["client": ["identityKey": "bundle:com.b"]]],
    ]
    let data = (try? PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0)) ?? Data()
    check(
        LiveActivityState.recentClients(in: ["DisplayInUseState": data]) == ["com.a", "/usr/local/bin/tool", "com.b"],
        "apps and tools without their prefix, unknown shapes left out")
    check(LiveActivityState.recentClients(in: [:]).isEmpty, "no state after a lock")
    check(LiveActivityState.recentClients(in: ["DisplayInUseState": Data([1])]).isEmpty, "a damaged state")
    check(LiveActivityState.hiddenClients(in: [:]) == [], "no key: nothing hidden")
    check(LiveActivityState.hiddenClients(in: ["APIUsageLiveActivityHiddenClients": 1]) == nil, "unknown shape: nil")

    let other = decoded(listData(rawList([(bundleKey("com.a"), listEntry(false))])))
    let added = other.flatMap { TrackedApplications.settingIndicator(false, in: $0) }
    check(added?.entries.map(\.bundleID) == [agent, "com.a"], "a missing entry is added")
    check(added?.entries.last?.isAllowed == false, "other entries stay as they are")
    check(added.flatMap { TrackedApplications.settingIndicator(false, in: $0) } == nil, "no change, no write")
    check(TrackedApplications.isProtected(agent, ownBundleID: own), "hiding apps still never touches it")
}

@MainActor
private func indicatorIconTests() {
    section("Access indicator: white icon")
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.startLocked()
        check(rig.list.isAllowed(agent) == true, "on while there is no icon")
        rig.watch.send(.added)
        check(rig.entry.isEmpty, "not switched off before MenuBarAgent has the icon")
        rig.watch.send(.shown)
        check(rig.entry == [false], "switched off right after")
        rig.watch.send(.shown)
        rig.clock.advance(by: .seconds(10))
        check(rig.entry == [false], "once: a second time would flash the icon")
        rig.watch.send(.removed)
        check(rig.entry == [false, true], "on again for the next icon")
        check(rig.list.isAllowed("com.a") == true, "no other entry is touched")
    }
    withTestDefaults { _, prefs in
        // As after unlocking on 27.3: MenuBarAgent's line comes first.
        let rig = Rig(prefs)
        rig.startLocked()
        rig.watch.send(.shown, .added)
        rig.clock.advance(by: .seconds(10))
        check(rig.entry == [false], "the two processes' lines may come in either order")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.startLocked()
        rig.watch.send(.added)
        rig.clock.advance(by: .milliseconds(100))
        check(rig.entry == [false], "without MenuBarAgent's line it goes off a moment after the agent's")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.hider.update(wanted: true)
        check(rig.watch.isOn && rig.list.isAllowed(agent) == true, "the log is read while hiding")
        rig.watch.send(.ready)
        rig.clock.advance(by: .milliseconds(500))
        check(rig.list.isAllowed(agent) == false, "an icon from before goes")
        // Within the second in which a late line would be ignored after a real icon.
        rig.clock.advance(by: .milliseconds(200))
        rig.entry = []
        rig.watch.send(.shown, .added)
        rig.clock.advance(by: .milliseconds(300))
        check(rig.entry.first == true && rig.entry.last == false, "an icon that finds the entry off: on, then off")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.startLocked()
        rig.watch.send(.added, .shown)
        rig.entry = []
        rig.hider.menuBarRestarted()
        rig.clock.advance(by: .seconds(2))
        rig.clock.advance(by: .milliseconds(300))
        check(rig.entry == [true, false], "after a MenuBarAgent restart the icon is removed again")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.startLocked()
        for _ in 0..<3 {
            rig.watch.send(.ended)
            rig.clock.advance(by: .seconds(5))
        }
        check(rig.watch.starts == 4 && rig.hider.problem == nil, "a log that stops is read again")
        rig.watch.send(.ended)
        check(rig.hider.problem == .failed && !rig.hider.isRunning, "three times, then it gives up")
        check(!rig.hider.hasRecord && rig.activities.hidden == [], "and shows the indicator")
        rig.hider.update(wanted: true)
        check(!rig.hider.isRunning, "not tried again by itself")
        rig.hider.reset()
        rig.hider.update(wanted: true)
        check(rig.hider.isRunning && rig.hider.problem == nil, "only when the user turns it on again")
    }
}

@MainActor
private func indicatorClientTests() {
    section("Access indicator: Live Activity")
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.activities.hidden = ["com.user"]
        rig.activities.recent = ["com.a", "com.user"]
        rig.activities.beforeWrite = {
            check(prefs.indicatorClients == ["com.a": false, own: false], "recorded before it is written")
        }
        rig.startLocked()
        rig.activities.beforeWrite = nil
        check(Set(rig.activities.hidden ?? []) == ["com.user", "com.a", own], "apps in use and CapyBar itself")
        check(prefs.indicatorClients == ["com.a": true, own: true], "confirmed; the user's own is not recorded")

        rig.watch.send(.liveActivity)
        rig.clock.advance(by: .zero)
        rig.activities.recent.insert("com.new")
        rig.clock.advance(by: .seconds(12))
        check(rig.activities.hidden?.contains("com.new") == true, "a new app is hidden once macOS lists it")

        rig.activities.hidden?.removeAll { $0 == "com.a" }
        rig.watch.send(.liveActivity)
        rig.clock.advance(by: .seconds(12))
        check(rig.activities.hidden?.contains("com.a") == false, "one the user shows in System Settings stays shown")
        check(prefs.indicatorShownClients == ["com.a"], "and that is remembered")

        rig.activities.hidden?.removeAll { $0 == own }
        rig.hider.restore()
        check(prefs.indicatorShownClients == ["com.a", own], "also when it was the last thing before Quit")
        check(rig.activities.hidden == ["com.user"], "restoring leaves the user's own hidden")
        rig.activities.recent = []
        rig.hider.update(wanted: true)
        check(rig.activities.hidden?.contains("com.new") == true, "apps seen before are hidden at once next time")
        check(rig.activities.hidden?.contains("com.a") == false, "except the one the user shows")
    }
}

@MainActor
private func indicatorRestoreTests() {
    section("Access indicator: putting it back")
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        check(!prefs.hidesIndicator, "off by default")
        rig.hider.update(wanted: false)
        check(rig.list.writes == 0 && rig.activities.writes == 0 && rig.watch.starts == 0, "off: nothing is touched")
        rig.activities.isWritable = false
        rig.hider.update(wanted: true)
        check(rig.hider.problem == .needsFile && rig.list.writes == 0, "without the file nothing is touched either")
        rig.activities.isWritable = true
        rig.startLocked()
        check(rig.hider.problem == nil && rig.hider.isRunning, "with it hiding starts")
        rig.watch.send(.added, .shown)
        rig.hider.update(wanted: false)
        check(rig.list.isAllowed(agent) == true && rig.activities.hidden == [], "turned off: both parts are back")
        check(!rig.watch.isOn && !rig.hider.hasRecord, "the log stops and the record is gone")
        rig.clock.advance(by: .seconds(30))
        check(rig.list.isAllowed(agent) == true, "nothing late switches it off again")
    }
    withTestDefaults { _, prefs in
        // A crash while hidden: a new process finds only the record.
        let crashed = Rig(prefs)
        crashed.startLocked()
        crashed.watch.send(.added, .shown)
        let next = Rig(prefs)
        next.list.value = crashed.list.value
        next.activities.hidden = crashed.activities.hidden
        check(next.hider.hasRecord, "the record outlives a crash")
        next.hider.update(wanted: false)
        check(next.list.isAllowed(agent) == true && next.activities.hidden == [], "the next launch puts it back")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.startLocked()
        rig.watch.send(.added, .shown)
        rig.activities.isWritable = false
        rig.activities.dropsWrites = true
        rig.hider.update(wanted: true)
        check(rig.hider.problem == .needsFile && rig.list.isAllowed(agent) == true, "file lost: the white icon is back")
        check(rig.hider.hasRecord && !rig.hider.restore(), "the rest stays recorded")
        rig.hider.update(wanted: false)
        check(rig.hider.problem == .stillHidden, "turned off without the file: it says so")
        rig.activities.dropsWrites = false
        check(rig.hider.restore() && !rig.hider.hasRecord, "until the file opens again")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.activities.dropsWrites = true
        rig.hider.update(wanted: true)
        check(rig.hider.problem == .failed && !rig.hider.isRunning, "a write macOS drops is noticed")
        check(rig.list.writes == 0, "and the menu bar list isn't touched")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.list.value = Data([1, 2, 3])
        rig.hider.update(wanted: true)
        check(rig.hider.problem == .failed && rig.list.writes == 0, "a list in an unknown format is never written")
        check(rig.activities.hidden == [], "and the Live Activity shows again")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.startLocked()
        rig.watch.send(.added, .shown)
        rig.list.value = listData(rig.list.raw + [bundleKey("com.odd"), "odd"])
        check(rig.hider.restore() && !rig.hider.hasRecord, "another app's odd entry doesn't stop it")
        check(rig.list.isAllowed(agent) == true, "the icon's entry is back on")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.list.add(agent, allowed: false)
        rig.startLocked()
        rig.hider.restore()
        check(rig.list.isAllowed(agent) == false, "an entry the user had off goes back off")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        prefs.synchronize = {
            rig.list.add("com.late")
            return true
        }
        rig.hider.update(wanted: true)
        check(rig.list.isAllowed("com.late") == true, "an app listed while the record is saved isn't dropped")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        rig.startLocked()
        rig.activities.recent = ["com.new"]
        prefs.synchronize = { false }
        rig.watch.send(.liveActivity)
        rig.clock.advance(by: .seconds(12))
        check(rig.activities.hidden?.contains("com.new") == false, "a retry doesn't skip the failed record either")
    }
    withTestDefaults { _, prefs in
        let rig = Rig(prefs)
        prefs.synchronize = { false }
        rig.hider.update(wanted: true)
        check(rig.activities.writes == 0 && rig.list.writes == 0, "nothing is written without a saved record")
    }
}
