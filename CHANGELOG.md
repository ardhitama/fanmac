# Changelog

All notable changes to FanMac will be documented in this file.

## [1.0.8] - 2026-12-14

### Performance
- **Batched multi-fan `smc-helper` writes and hand-backs**: sets and hands back all fans in a single `sudo smc-helper` invocation with parallel manual-mode unlock and direct SMC key writes, halving privileged process spawns and cutting redundant SMC kernel traps (prompts once to **Update Helper** on upgrade).
- **Lower idle CPU and battery wakeups**: removed `AppDelegate.iconUpdateTimer`, runs `StatusBarManager`'s power timer only while in `"power"` mode, added `Timer.tolerance` coalescing across all repeating timers, cached `AppleSmartBattery`'s IORegistry handle with a lightweight power-only read (~11× faster in `"power"` menu-bar mode), and made `BatteryInfo` `Equatable`.
- **Faster sensor polling and view-model dispatch**: compacts discovered CPU/GPU SMC sensors into dense arrays after the first poll, uses monotonic uptime for GPU power-gate smoothing, and removes redundant main-queue Combine hops per sensor property.
- **Zero idle `ControlServer` thread**: replaced the parked `accept()` thread with `DispatchSource.makeReadSource`, replaced the 50 ms cold-start `usleep` poll with a condition signal, and reused JSON encoders/decoders.
- **Leaner popover and `fanmac` CLI**: skips `GeometryReader` frame tracking and drop zones while not editing widgets, skips redundant `AutoCurveGraph` curve recomputes via `.equatable()`, cuts `fanmac watch` idle wakeups ~8× via deadline-driven `poll`, precomputes ANSI prefixes, and uses zero-copy UTF-8 terminal writes.

## [1.0.7] - 2026-12-14

### Fixes
- **Left-click immediately after closing the right-click menu**: right-click now opens the context menu on `rightMouseUp` (and Control+`leftMouseDown` defers past the button's mouse-down tracking loop) so `NSMenu`'s modal loop never swallows `NSStatusBarButton`'s `mouseUp` and eats the following left-click (`right click -> left click -> left click` now opens the popover on the first left-click after dismissal).

## [1.0.6] - 2026-12-14

### Fixes
- **Right-click menu toggle**: right-clicking (or Control-clicking) the menu bar icon while its context menu is open now closes the menu cleanly instead of staying open or immediately reopening via AppKit's right-click pass-through.
- **Zero Swift 6 concurrency warnings**: removed the `NSEvent` non-`Sendable` warning from the local event monitor in `MenuBarPopover`.

## [1.0.5] - 2026-12-14

### Fixes
- **Reliable menu bar toggle**: switched the popover from `.transient` + `leftMouseUp` to `.applicationDefined` + `leftMouseDown` with synchronous close and explicit outside-click, Escape, and app-deactivation monitors. Clicking the menu bar icon now behaves as an immediate, deterministic open/close toggle without AppKit auto-dismissing on mouse-down and reopening on mouse-up.

## [1.0.4] - 2026-12-14

### Fixes
- **Menu bar re-click while FanMac is active**: blocks `.transient` dismissal even when macOS deactivates the popover with a non-mouse `NSApp.currentEvent` (such as `.appKitDefined`) while the pointer is pressed in the status item's column, with a bounded fallback window if macOS still force-closes on mouse-down.
- **Guard `NSEvent.eventNumber` to mouse events only**: prevents an AppKit `NSInternalInconsistencyException` if the status item is triggered with a non-mouse current event (such as keyboard or VoiceOver activation).

## [1.0.3] - 2026-12-14

### Fixes
- **Menu bar click and toggle behaviour (aligned with Cleven)**: highlights the menu bar icon while the popover is open, uses cooperative app activation (`NSApp.activate()`) instead of forcibly stealing focus from the frontmost window, animates popover close via `performClose(nil)`, and checks the full menu-bar column (including above/below the button on notched displays) using the event's screen coordinates so re-clicking the icon always closes the popover cleanly.

## [1.0.2] - 2026-12-14

### Changes
- **Apple Silicon (`arm64`) only**: dropped legacy Intel SMC keys, `fpe2` parsing/encoding, and `x86_64` build slices for a leaner app and helper.
- **Removed legacy `tests.fan` migration and pre-1.0 `/usr/local/bin/smc-helper` cleanup**.
- **Clean Swift 6 build**: marked `FanRPMBounds` as `nonisolated` to eliminate actor-isolation compiler warnings.

## [1.0.1] - 2026-12-14

### Fixes
- **Clicking the menu bar icon while the popover is open closes it**: previously, the transient popover closed on mouse-down and immediately reopened on mouse-up.
- **Battery capacity and health on newer macOS**: reads `DesignCapacity`, `NominalChargeCapacity`, `AppleRawMaxCapacity` and `AppleRawCurrentCapacity` from `AppleSmartBattery`'s nested `BatteryData` dictionary as well as the top level, so Health and Capacity show accurately instead of defaulting to 100%.
- **Sleep and quit fan hand-back edge cases**: clears queued targets on sleep even when a previous write is still in flight, cancels pending wake retries on sleep or quit, prevents orphaned Auto timers, avoids claiming FanMac control when the initial write fails, and skips redundant writes when `fanmac auto` changes multiple curve settings at once.
- **Dashboard drag-and-drop and layout safety**: allows dragging a widget to the end of its own row, allows adding full-width widgets to an empty 1-column row, sanitizes persisted layouts on load, and fixes slider snapping at non-multiple upper bounds and the stuck manual-slider spinner.
- **Root helper and CLI hardening**: `smc-helper` checks the SMC firmware result byte on reads and writes, validates integer arguments strictly, avoids signed-shift UB, and skips the 200 ms unlock sleep when a fan is already in manual mode; `fanmac` rejects non-finite numeric arguments and handles `EINTR` on socket reads/writes.

### Performance
- **Faster SMC polling**: caches hardware-absent SMC keys (`0x84`), precomputes 4-character key codes, parses SMC bytes without per-read heap allocations, caches constant fan min/max limits once read, and skips unchanged status bar redraws.
- **Faster steady-state fan writes**: `smc-helper` skips the 200 ms mode-unlock verification delay when the fan is already in manual mode (falling back to full unlock on firmware rejection).

## [1.0.0] - 2026-11-21

FanMac's first stable release: a menu bar app and `fanmac` command that monitor a Mac's temperatures and control its fans, for macOS 26.1 or later on Apple Silicon and Intel.

### Features
- **Auto**: the fans follow the hotter of the CPU and GPU. They stay at their minimum up to **Speed up from** (40–90 °C), then rise to **Max speed**, which they reach at 90 °C at the Standard **Response**. A rise of 100 RPM goes out at once; a fall waits until it has lasted 10 seconds, so the fans don't chase every degree.
- **Manual**: every fan, or each fan on its own, holds the speed you choose.
- **Every fan stays within its limits**: FanMac never sets a fan below the minimum or above the maximum speed the Mac reports.
- **Fans go back to macOS**: when the Mac sleeps, when FanMac quits, and when Auto can't read a temperature. If FanMac crashes or is force quit, a watchdog process returns them within about a second. If another app hands the fans to macOS or sets its own speed while FanMac runs, FanMac takes them back within a few seconds.
- **Monitoring**: CPU and GPU temperatures, fan speeds and thermal pressure, plus power draw and battery health on laptops, in a popover whose widgets you arrange. The menu bar can show the temperature, power or fan speed next to the icon.
- **Alerts**: a notification when the CPU passes your alert temperature, and an option to switch to Auto when it does.
- **Terminal**: `fanmac watch` is a live view with keyboard control; `fanmac status [--json]`, `fanmac manual` and `fanmac auto` read and change the fans from scripts; `fanmac version` shows the version and license.
- **One password, once**: a small root helper changes the fan speeds. FanMac installs it after one administrator prompt, checking first that it is signed by the same developer as the app, and asks to update it when a release changes it.
- **Install with Homebrew**: `brew install --cask fanmac` installs the app and the `fanmac` command. Releases are signed, notarized and carry a build provenance attestation.
- **Private**: FanMac makes no network connections and collects nothing.

### For users of the 0.x preview releases
- **Auto's Response is back to Standard**: the previews read a Response that was never moved as the quietest, which holds the fans at their minimum at any temperature, and saved it with any other change. FanMac 1.0 resets a Response of the quietest saved by a preview to Standard, once; any other Response stays. If you chose the quietest on purpose, choose it again.
- **Auto is the default**: FanMac starts in Auto at the Standard Response when no mode was ever saved. The previews held the fans at 2000 RPM in Manual.
- **Opening Settings could quit FanMac**: when the Settings form measured a fraction of a point, which a window can't be, the window resized back and forth until macOS stopped FanMac. On a MacBook Pro running macOS 27, 0.2.3 quit each time Settings opened. The window now rounds its height up.
- **Update Helper**: the helper changed, so FanMac asks once for your password to update it. `fanmac status` now says whether the helper needs installing or updating, and how; it said to install a helper that only needed an update.
- **Auto sends its speed again after a failed write**: the previews counted a speed as sent before the helper wrote it, so after a failure the fans could keep a lower speed until the temperature rose further.
- **Fewer password prompts**: when the helper isn't allowed to run, FanMac asks for a password once rather than once for each fan and again at each change of Auto's speed, and never as the Mac goes to sleep.
- **Install Helper works the first time**: the previews kept showing "The helper is missing" after the first install, which asked for the password again.
- **Steadier readings**: a fan limit or speed that fails to read keeps its last good value instead of a fallback, which moved Auto's curve and clamped saved speeds; a fan whose speed failed to read at launch is still counted; values that aren't numbers no longer crash FanMac.
- **One-fan Macs**: `fanmac manual 3000 --fan 1` turned on separate speeds, which left the popover's slider changing nothing.
- **Battery temperature** is read in hundredths of a degree, as other tools read it.
- **Licensing**: Settings has an About section with the version, copyright and license, and the app carries the GPL and FanMac's notices. The FanMac name and icon are now covered by an additional term (see NOTICE).
