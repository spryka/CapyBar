# CapyBar backlog

Open issues with hiding through macOS’s [Allow in the Menu Bar list](HOW_IT_WORKS.md#hiding). Use a fake list, Accessibility responses and clicks for regression tests.

## High priority

### 1. Say why a reveal failed and offer a retry

When CapyBar switches an app on to open its menu and finds no icon, the app stays in the panel with a note. Only an unlisted Dock app with no place in the bar is dropped as having no icon. The note doesn't say whether the switch really went on.

- [ ] After a failed reveal, check that the switch is on and Accessibility is still granted, and say so in the note if not.
- [ ] Offer a retry in the note.

See [CubbyController](../Sources/CapyBar/CubbyController.swift) and [MenuBarScanner](../Sources/CapyBarCore/MenuBarScanner.swift).

## Medium priority

### 2. Explain how to restore icons before Homebrew removes settings

After a crash there may be no running copy for Homebrew to quit. Running `brew uninstall --cask --zap capybar` can then delete `switchedOffEntries` while the system switches remain off.

- [ ] Update the [README](../README.md) and [website](../site/index.html). Before using `--zap`, reopen CapyBar while holding Option or choose **Show All Icons**, confirm the icons are back, then quit.
- [ ] Include the recovery path if CapyBar cannot open the list or has already been removed. Switch the affected apps back on in **System Settings › Menu Bar**.

## Architectural limitation

### 3. Limit lost updates after the final list read

CapyBar already rechecks the plan before writing and retries one conflict. Another writer can still add an entry or change a switch between the last read and the write. CFPreferences replaces the entire `trackedApplications` value, so that edit can be lost even when CapyBar’s own changes read back correctly.

- [ ] Extend the `beforeWrite` cases in [MenuBarSwitchesTests](../Sources/CapyBarTests/MenuBarSwitchesTests.swift) (a new entry is covered) to a user changing an unrelated switch. Record which conflicts the read-back can detect.
- [ ] Investigate whether the remaining window can be narrowed safely. Preserve the write-ahead record and bounded retry. Document any remaining cases in [Reliability](RELIABILITY.md).
