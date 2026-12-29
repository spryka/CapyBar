import Foundation
import os

private let logger = Log.logger("indicator")

/// Hides macOS's "System & App Protection Override" indicator, which shows while apps use
/// Accessibility. It has two parts, drawn by the same agent:
///
/// - the blue Live Activity, which goes with macOS's own per-app switch (`LiveActivityStore`);
/// - the white menu bar icon macOS puts in its place. It ignores a switch in the "Allow in
///   the Menu Bar" list that is already off when the icon appears; only a change from on to
///   off after that removes it. So the entry stays on while there is no icon, and goes off
///   once MenuBarAgent has one, which only the system log tells (`IndicatorWatch`).
///
/// Fail open: what CapyBar changed is recorded before it is written, and `restore` puts it
/// back. After a crash the white icon returns by itself, since its entry is already off.
@MainActor
package final class IndicatorHider {
    package enum Problem: Equatable, Sendable {
        /// The Live Activity file can't be written: it has to be picked (again).
        case needsFile
        /// The list, the file or the system log didn't work.
        case failed
        /// It should show again, and the Live Activity file couldn't be changed back.
        case stillHidden
        /// Only administrators may read the system log.
        case needsAdministrator
    }

    /// How long the entry stays on before it goes off again, so MenuBarAgent sees a change.
    static let flipDelay: Duration = .milliseconds(300)
    /// MenuBarAgent has the icon within about 35 ms of the agent's `added`. Only for when it
    /// doesn't say so.
    static let addedDelay: Duration = .milliseconds(100)
    /// Two processes log, so `added` may come after the icon it is about was switched off.
    static let lateLineWindow: Duration = .seconds(1)
    /// From the start of the log to the first try at an icon that was there before.
    static let settleDelay: Duration = .milliseconds(500)
    static let agentRestartDelay: Duration = .seconds(2)
    /// The agent saves which apps use Accessibility up to about 10 s late.
    static let clientChecks: [Duration] = [.zero, .seconds(3), .seconds(12)]
    static let watchRestartDelay: Duration = .seconds(5)
    static let maxWatchRestarts = 3

    private let list: any AllowListStore
    private let activities: any LiveActivityStore
    private let watch: any IndicatorWatching
    private let prefs: Preferences
    private let ownBundleID: String
    private let scheduler: any OneShotScheduler

    package private(set) var isRunning = false
    package private(set) var problem: Problem? {
        didSet { if problem != oldValue { onProblemChange?(problem) } }
    }
    package var onProblemChange: (@MainActor (Problem?) -> Void)?

    private var watchRestarts = 0
    /// What comes next for the white icon; a newer step replaces it.
    private var step: ScheduledAction?
    /// An icon was just switched off, and the agent's line about it may still come.
    private var lateLine: ScheduledAction?
    private var checks: [ScheduledAction] = []
    private var watchRestart: ScheduledAction?

    package init(
        list: any AllowListStore, activities: any LiveActivityStore, watch: any IndicatorWatching,
        prefs: Preferences, ownBundleID: String, scheduler: any OneShotScheduler = TaskScheduler()
    ) {
        self.list = list
        self.activities = activities
        self.watch = watch
        self.prefs = prefs
        self.ownBundleID = ownBundleID
        self.scheduler = scheduler
    }

    /// CapyBar changed something that isn't put back yet.
    package var hasRecord: Bool { prefs.indicatorEntryBefore != nil || !prefs.indicatorClients.isEmpty }

    /// Level-triggered, like `MenuBarSwitches.apply`: safe to call again at any time.
    package func update(wanted: Bool) {
        guard wanted else {
            problem = (isRunning || hasRecord) && !restore() ? .stillHidden : nil
            return
        }
        guard activities.isWritable else {
            if isRunning || prefs.indicatorEntryBefore != nil { restore() }
            problem = .needsFile
            return
        }
        if problem != .failed { problem = nil }
        // A failed start stays failed until the user turns hiding on again (`reset`).
        guard !isRunning, problem == nil else { return }
        start()
    }

    /// The user turned hiding on: forget an earlier failure.
    package func reset() {
        problem = nil
        watchRestarts = 0
    }

    /// A new MenuBarAgent draws the icon again, with its entry already off.
    package func menuBarRestarted() {
        guard isRunning else { return }
        plan(after: Self.agentRestartDelay) { $0.hideIcon() }
    }

    /// Puts both parts back. False when a Live Activity stays hidden; the record then stays
    /// for the next try. So it does for the white icon's entry, but that one hides nothing
    /// by itself: macOS ignores it for the next icon.
    @discardableResult
    package func restore() -> Bool {
        stop()
        if let before = prefs.indicatorEntryBefore, setEntry(before, restoring: true) {
            prefs.indicatorEntryBefore = nil
        }
        if !prefs.indicatorClients.isEmpty, let hidden = activities.read()?.hidden {
            rememberShown(hidden)
            // Pending again: if this fails halfway, an app shown here isn't the user's choice.
            let ours = prefs.indicatorClients.mapValues { _ in false }
            prefs.indicatorClients = ours
            if activities.setHidden(hidden.intersection(ours.keys), false) { prefs.indicatorClients = [:] }
        }
        _ = prefs.synchronize()
        if hasRecord {
            logger.error("couldn't put the access indicator back")
        } else {
            logger.info("access indicator shown again")
        }
        return prefs.indicatorClients.isEmpty
    }

    // MARK: - Running

    private func start() {
        guard hideClients(), setEntry(true) else { return fail("couldn't change the indicator's settings") }
        isRunning = true
        logger.info("hiding the access indicator")
        startWatch()
    }

    private func startWatch() {
        watch.start { [weak self] event in self?.handle(event) }
    }

    private func stop() {
        isRunning = false
        watch.stop()
        cancelStep()
        checks.forEach { $0.cancel() }
        checks = []
        watchRestart?.cancel()
        watchRestart = nil
    }

    private func fail(_ message: String) {
        logger.error("\(message, privacy: .public)")
        restore()
        problem = .failed
    }

    private func handle(_ event: IndicatorEvent) {
        guard isRunning else { return }
        if event != .ready, event != .ended { watchRestarts = 0 }
        switch event {
        case .ready:
            // An icon may be there from before.
            plan(after: Self.settleDelay) { $0.hideIcon() }
        case .shown:
            // Not before: a change MenuBarAgent reads ahead of the icon is lost.
            guard entryIsOn == true else { return }
            switchOff()
            lateLine = scheduler.schedule(after: Self.lateLineWindow) { [weak self] in self?.lateLine = nil }
        case .added:
            guard lateLine == nil else { return }
            if entryIsOn == true { plan(after: Self.addedDelay) { $0.switchOff() } } else { flip() }
        case .removed:
            cancelStep()
            _ = setEntry(true)
        case .liveActivity:
            // An app that isn't hidden yet uses Accessibility.
            checks.forEach { $0.cancel() }
            checks = Self.clientChecks.map { delay in
                scheduler.schedule(after: delay) { [weak self] in
                    _ = self?.hideClients()
                }
            }
        case .ended:
            guard watchRestarts < Self.maxWatchRestarts else { return fail("the system log can't be read") }
            watchRestarts += 1
            watchRestart = scheduler.schedule(after: Self.watchRestartDelay) { [weak self] in self?.startWatch() }
        }
    }

    // MARK: - The white icon

    /// An icon that may be there already.
    private func hideIcon() {
        if entryIsOn == true { switchOff() } else { flip() }
    }

    /// On, a moment, off: MenuBarAgent acts on the change only.
    private func flip() {
        _ = setEntry(true)
        plan(after: Self.flipDelay) { $0.switchOff() }
    }

    private func switchOff() {
        cancelStep()
        _ = setEntry(false)
    }

    private func plan(after delay: Duration, _ action: @escaping @MainActor (IndicatorHider) -> Void) {
        cancelStep()
        step = scheduler.schedule(after: delay) { [weak self] in
            guard let self else { return }
            step = nil
            action(self)
        }
    }

    private func cancelStep() {
        step?.cancel()
        step = nil
        lateLine?.cancel()
        lateLine = nil
    }

    private func readList() -> TrackedApplications.List? {
        guard list.access == .granted, case .value(let value) = list.read(),
            case .success(let decoded) = TrackedApplications.decode(value)
        else { return nil }
        return decoded
    }

    private func isOn(in list: TrackedApplications.List) -> Bool? {
        TrackedApplications.state(of: TrackedApplications.indicatorID, in: list.entries)
    }

    private var entryIsOn: Bool? { readList().flatMap(isOn) }

    /// `restoring` also works in a list with an odd entry of another app, as for hidden apps.
    private func setEntry(_ allowed: Bool, restoring: Bool = false) -> Bool {
        if !restoring, prefs.indicatorEntryBefore == nil {
            // Recorded first: a crash right after the write must leave a trace.
            guard let list = readList(), list.issue == nil else { return false }
            prefs.indicatorEntryBefore = isOn(in: list) ?? true
            guard prefs.synchronize() else {
                prefs.indicatorEntryBefore = nil
                return false
            }
        }
        // Read after that: MenuBarAgent may have added an app meanwhile.
        guard let current = readList(), restoring || current.issue == nil else { return false }
        if restoring, isOn(in: current) == nil {
            return !current.keyedBundleIDs.contains(TrackedApplications.indicatorID)
        }
        guard let changed = TrackedApplications.settingIndicator(allowed, in: current) else { return true }
        guard let data = TrackedApplications.encode(changed), list.write(data) else {
            logger.error("couldn't switch the access icon's entry")
            return false
        }
        return entryIsOn == allowed
    }

    // MARK: - The blue Live Activity

    /// Hides the Live Activity of every app seen using Accessibility, and CapyBar's own.
    /// Apps the user hid are left alone, and one the user shows again in System Settings
    /// stays shown.
    private func hideClients() -> Bool {
        guard let (hidden, recent) = activities.read() else { return false }
        rememberShown(hidden)
        let seen = recent.union(prefs.indicatorKnownClients).union([ownBundleID])
            .filter(Preferences.isValidClientID)
        prefs.indicatorKnownClients = seen
        let new = seen.subtracting(hidden).subtracting(prefs.indicatorShownClients)
        guard !new.isEmpty else { return true }
        for id in new { prefs.indicatorClients[id] = false }
        guard prefs.synchronize() else { return false }
        guard activities.setHidden(new, true) else {
            logger.error("couldn't hide the Live Activity")
            return false
        }
        for id in new { prefs.indicatorClients[id] = true }
        _ = prefs.synchronize()
        logger.info("Live Activity hidden for \(new.count, privacy: .public) more apps")
        return true
    }

    /// An app CapyBar hid that shows again: the user's choice in System Settings.
    private func rememberShown(_ hidden: Set<String>) {
        let shown = prefs.indicatorClients.filter { $0.value && !hidden.contains($0.key) }.keys
        guard !shown.isEmpty else { return }
        prefs.indicatorShownClients.formUnion(shown)
        for id in shown { prefs.indicatorClients[id] = nil }
    }
}
