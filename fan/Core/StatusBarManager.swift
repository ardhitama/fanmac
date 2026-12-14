//
//  StatusBarManager.swift
//  FanMac
//  Copyright (C) 2026 Ardhitama
//  SPDX-License-Identifier: GPL-3.0-or-later
//  Additional terms for the FanMac name and icon: see NOTICE.
//
//  Static status bar icon with dynamic display text (temp / power / fan load)
//

import AppKit
import SwiftUI
import Combine

class StatusBarManager: ObservableObject {
    private var statusItem: NSStatusItem?
    private var menuBarPopover: MenuBarPopover?
    private var menuToggleGate = StatusBarPopoverGate()
    private var activeMenuTracker: StatusBarMenuTracker?
    private var refreshTimer: Timer?
    /// Builds the popover's SwiftUI content on demand, editing its widgets
    /// when asked. Kept as a factory (not a retained view) so the heavy
    /// hierarchy — dashboard gauges, Metal glass panels, the spinning-fan
    /// animation — exists only while the popover is open.
    var popoverContentProvider: ((_ editingWidgets: Bool) -> NSViewController)?
    private var lastRenderedText: String?
    /// The app icon's pinwheel, a template image in the asset catalog
    /// (`scripts/generate-app-icon.py` draws it), so the system tints it to
    /// match every other menu-bar glyph. It is intentionally static: a
    /// per-frame redraw of the status item forces AppKit (and any menu-bar
    /// manager observing it) to recomposite continuously, pegging a core even
    /// while the item is hidden. Information lives in the title text, not motion.
    private let fanIcon = NSImage(resource: .menuBarIcon)
    /// Latest sampled RPM per fan (from SMC).
    private var cachedFanSpeeds: [Int] = []
    private var cachedFanMinRPM: [Int] = []
    private var cachedFanMaxRPM: [Int] = []
    private var currentTemperature: Double?
    private var displayMode: String = "temperature"

    /// Whether the menu's **Edit Widgets** is available: the popover shows
    /// its widgets only once the helper is ready and the sensors read.
    var canEditWidgets: () -> Bool = { true }
    /// Called when the user chooses **Settings…** from the status item menu.
    var onOpenSettings: (() -> Void)?
    /// Called when the user chooses **Hide Menu Bar Icon** from the status item menu.
    var onHideIcon: (() -> Void)?
    /// Called when the user chooses **Quit FanMac** from the status item menu.
    var onQuitApp: (() -> Void)?

    var isStatusItemVisible: Bool { statusItem != nil }
    
    func setupStatusBar() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if MenuBarIconPreferences.isHidden {
                self.ensurePopoverExists()
                return
            }
            self.createStatusItemIfNeeded()
            self.updateRefreshTimerState()
        }
    }

    /// Runs the 3-second battery power timer only while the status item is
    /// visible and showing `"power"`; all other modes are pushed directly from
    /// `SystemMonitor` readings with zero extra idle wakeups.
    private func updateRefreshTimerState() {
        if statusItem != nil, displayMode == "power" {
            guard refreshTimer == nil else { return }
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                self?.refreshDisplay()
            }
            refreshTimer?.tolerance = 0.75
            RunLoop.current.add(refreshTimer!, forMode: .common)
        } else {
            refreshTimer?.invalidate()
            refreshTimer = nil
        }
    }

    private func ensurePopoverExists() {
        if let menuBarPopover {
            menuBarPopover.anchor = statusItem?.button
        } else {
            menuBarPopover = MenuBarPopover(anchor: statusItem?.button)
        }
    }

    private func createStatusItemIfNeeded() {
        guard statusItem == nil else { return }
        createStatusItem()
    }
    
    private func createStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        guard let button = statusItem?.button else {
            return
        }
        
        // The title stays empty until the first reading; updateDisplay sets it.
        button.image = fanIcon
        button.imagePosition = .imageOnly
        button.toolTip = "FanMac"
        button.setAccessibilityLabel("FanMac")

        // Left-click toggles the popover on press (avoiding mouse-down/mouse-up
        // dismiss races); right-click fires on mouse-up so NSMenu's modal loop
        // never runs nested inside NSStatusBarButton's mouseDown tracking loop
        // (which would otherwise consume rightMouseUp and eat the next click).
        button.sendAction(on: [.leftMouseDown, .rightMouseUp])
        button.action = #selector(statusBarButtonClicked(_:))
        button.target = self
        lastRenderedText = nil
        
        ensurePopoverExists()
    }

    /// Removes the menu bar icon while keeping monitoring and popover state alive.
    func hideMenuBarIcon(persist: Bool = true) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.closePopover()

            if persist {
                MenuBarIconPreferences.isHidden = true
            }

            if let item = self.statusItem {
                NSStatusBar.system.removeStatusItem(item)
                self.statusItem = nil
            }
            self.menuBarPopover?.anchor = nil
            self.updateRefreshTimerState()

            print("StatusBar: Menu bar icon hidden")
        }
    }

    /// Restores the menu bar icon after it was hidden.
    func showMenuBarIcon(persist: Bool = true) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            if persist {
                MenuBarIconPreferences.isHidden = false
            }

            self.createStatusItemIfNeeded()
            self.updateRefreshTimerState()
            self.setDisplayMode(self.displayMode)
            self.updateDisplay()

            print("StatusBar: Menu bar icon shown")
        }
    }
    
    func updateIcon(fanSpeeds: [Int], fanMinSpeeds: [Int], fanMaxSpeeds: [Int], temperature: Double?) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.cachedFanSpeeds = fanSpeeds
            self.cachedFanMinRPM = fanMinSpeeds
            self.cachedFanMaxRPM = fanMaxSpeeds
            self.currentTemperature = temperature
            self.updateDisplay()
        }
    }

    /// Mean utilization in \([0,100]\) across fans using each fan's SMC min/max span.
    private func averageFanLoadPercent() -> Int {
        FanRPMBounds.averageLoadPercent(
            speeds: cachedFanSpeeds,
            minSpeeds: cachedFanMinRPM,
            maxSpeeds: cachedFanMaxRPM
        )
    }

    func setDisplayMode(_ mode: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.displayMode = mode
            self.updateRefreshTimerState()
            if mode == "power" {
                BatteryMonitor.shared.refreshSystemPower()
            }
            self.updateDisplay()
        }
    }
    
    /// Power changes between fan readings, and only the open popover reads
    /// the battery otherwise, so Power in the menu bar reads it here.
    func refreshDisplay() {
        if displayMode == "power" {
            BatteryMonitor.shared.refreshSystemPower()
        }
        updateDisplay()
    }

    private func updateDisplay() {
        guard let button = statusItem?.button else { return }
        
        let text = getDisplayText()
        guard text != lastRenderedText else { return }
        lastRenderedText = text
        // With no text, the icon stands alone, without a title's padding.
        button.imagePosition = text.isEmpty ? .imageOnly : .imageLeft
        // VoiceOver names the app, then reads what the title shows.
        button.setAccessibilityLabel(text.isEmpty ? "FanMac" : "FanMac, \(text)")
        if text.isEmpty {
            button.title = ""
        } else {
            // A compact font keeps the item short.
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular)
            ]
            button.attributedTitle = NSAttributedString(string: text, attributes: attrs)
        }
    }
    
    private func getDisplayText() -> String {
        let battery = BatteryMonitor.shared
        return Self.displayText(
            mode: displayMode,
            temperature: currentTemperature,
            battery: battery.hasBattery ? battery.batteryInfo : nil,
            // No speeds yet, or a Mac without fans.
            fanLoadPercent: cachedFanSpeeds.isEmpty ? nil : averageFanLoadPercent()
        )
    }

    /// The menu bar choice in effect. A Mac without fans has no Fan Speed, and
    /// one without a battery no power reading, so those choices show what the
    /// menu bar shows in their place. Settings shows the same choice.
    static func effectiveDisplayMode(_ stored: String, hasBattery: Bool, hasFans: Bool) -> String {
        switch stored {
        case "fanSpeedPercentage" where !hasFans:
            return "temperature"
        case "power" where !hasBattery:
            return hasFans ? "fanSpeedPercentage" : "temperature"
        default:
            return stored
        }
    }

    /// The text next to the icon. `battery` is nil on a Mac without one;
    /// `fanLoadPercent` is nil until the fans are read, and on a Mac without fans.
    static func displayText(mode: String, temperature: Double?, battery: BatteryInfo?, fanLoadPercent: Int?) -> String {
        let temperatureText = temperature.map { String(format: "%.0f°", $0) } ?? "--°"
        switch effectiveDisplayMode(mode, hasBattery: battery != nil, hasFans: fanLoadPercent != nil) {
        case "none":
            return ""
        case "power":
            // What the whole Mac draws, as the popover's Power card shows it.
            return battery?.systemPowerWatts.map { String(format: "%.1fW", $0) } ?? "--W"
        case "fanSpeedPercentage":
            return fanLoadPercent.map { "\($0)%" } ?? temperatureText
        default:
            return temperatureText
        }
    }

    @objc private func statusBarButtonClicked(_ sender: NSButton) {
        let event = NSApp.currentEvent
        let eventNumber = MenuBarPopover.mouseEventNumber(from: event)
        let isSecondary = event?.type == .rightMouseDown
            || event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if isSecondary {
            if event?.type == .leftMouseDown || event?.type == .rightMouseDown {
                // Defer past NSStatusBarButton's mouseDown tracking loop so
                // NSMenu's modal loop cannot swallow the button's mouseUp.
                DispatchQueue.main.async { [weak self] in
                    self?.showMenu(eventNumber: eventNumber)
                }
            } else {
                showMenu(eventNumber: eventNumber)
            }
        } else {
            togglePopover(eventNumber: eventNumber)
        }
    }

    /// The item's menu, on a right or Control-click: Quit FanMac last on ⌘Q,
    /// as other menu bar items have it. The popover has no menu of its own;
    /// its actions are here.
    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ action: Selector, key: String = "", enabled: Bool = true) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.target = self
            entry.isEnabled = enabled
            return entry
        }
        menu.addItem(item("Edit Widgets", #selector(contextMenuEditWidgets), enabled: canEditWidgets()))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(contextMenuOpenSettings), key: ","))
        menu.addItem(item("Hide Menu Bar Icon", #selector(contextMenuHideIcon)))
        menu.addItem(.separator())
        menu.addItem(item("Quit FanMac", #selector(contextMenuQuitApp), key: "q"))
        return menu
    }

    private func showMenu(eventNumber: Int? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        guard menuToggleGate.actionForButtonClick(
            isPopoverShown: false,
            isSecondaryClick: false,
            eventNumber: eventNumber,
            timestamp: now
        ) != .ignoreAlreadyDismissed else {
            return
        }
        menuBarPopover?.closeImmediately()
        // Shown as the item's own menu, so the menu bar places it and shows
        // the item pressed, as it does every other item's.
        guard let statusItem else { return }
        let menu = contextMenu()
        var dismissedByTracker = false
        let tracker = StatusBarMenuTracker(
            openingEventNumber: eventNumber,
            isPointOnAnchor: { [weak self] point in
                self?.menuBarPopover?.isPointInAnchorColumn(point) == true
            },
            onDismissedOnAnchor: { [weak self] dismissEventNumber in
                dismissedByTracker = true
                self?.menuToggleGate.recordDidClose(
                    isMouseDownOnStatusButton: true,
                    eventNumber: dismissEventNumber,
                    timestamp: ProcessInfo.processInfo.systemUptime
                )
            }
        )
        menu.delegate = tracker
        activeMenuTracker = tracker
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
        tracker.stop()
        activeMenuTracker = nil

        // If NSMenu itself closed while the pointer was on the status bar icon
        // (e.g. a second right-click that NSMenu dismissed and re-delivered),
        // suppress that exact click from immediately reopening the menu.
        if !dismissedByTracker, menuBarPopover?.isPointInAnchorColumn(NSEvent.mouseLocation) == true {
            let closeEvent = NSApp.currentEvent
            let closeEventNumber = MenuBarPopover.mouseEventNumber(from: closeEvent)
            if closeEventNumber == nil || closeEventNumber != eventNumber {
                menuToggleGate.recordDidClose(
                    isMouseDownOnStatusButton: true,
                    eventNumber: closeEventNumber,
                    timestamp: ProcessInfo.processInfo.systemUptime
                )
            }
        }
    }

    @objc private func contextMenuEditWidgets() {
        showPopover(editingWidgets: true)
    }

    @objc private func contextMenuOpenSettings() {
        onOpenSettings?()
    }

    @objc private func contextMenuHideIcon() {
        onHideIcon?()
    }

    @objc private func contextMenuQuitApp() {
        onQuitApp?()
    }

    private func togglePopover(eventNumber: Int?) {
        guard let menuBarPopover else { return }
        guard let popoverContentProvider else {
            print("StatusBar: Popover content provider is nil")
            return
        }
        let opened = menuBarPopover.toggle(eventNumber: eventNumber) {
            popoverContentProvider(false)
        }
        guard opened else { return }
        // Cooperative activation gives the popover keyboard focus when macOS
        // allows it without forcibly stealing focus from another app.
        NSApp.activate()
    }

    private func showPopover(editingWidgets: Bool) {
        guard let menuBarPopover else { return }
        guard let popoverContentProvider else {
            print("StatusBar: Popover content provider is nil")
            return
        }
        let opened = menuBarPopover.show {
            popoverContentProvider(editingWidgets)
        }
        guard opened else { return }
        NSApp.activate()
    }

    func closePopover() {
        menuBarPopover?.close()
    }

    deinit {
        refreshTimer?.invalidate()
    }
}

/// The menu bar item's popover, shown from the item's button: clicking the
/// item toggles it open and closed, and clicking outside, pressing Escape, or
/// switching away closes it.
///
/// Uses `.applicationDefined` instead of `.transient` so AppKit never
/// auto-closes the popover behind our back on mouse-down when re-clicking the
/// status bar button. Every dismissal path is owned explicitly here.
@MainActor
final class MenuBarPopover: NSObject, NSPopoverDelegate {
    /// Its content reaches under the arrow, so the content's frost fills the
    /// arrow too.
    let popover = NSPopover()
    /// What happens once it has closed, however it closed.
    var didClose: () -> Void = {}
    /// The button it shows from, which shows pressed while it's open.
    weak var anchor: NSButton?
    /// Closes it on a press in another app while it's open.
    private var outsidePresses: Any?
    /// Closes it on a press in another of FanMac's windows or Escape, and
    /// preserves the button highlight after the opening click's mouse-up.
    private var localEvents: Any?
    /// Closes it when FanMac resigns active (e.g. Cmd+Tab), unless the user
    /// is clicking the status item itself.
    private var resignActiveObserver: NSObjectProtocol?
    /// Deduplicates same-press monitor close vs button action so a single click
    /// can never close and immediately reopen the popover.
    private var gate = StatusBarPopoverGate()
    /// Injectable mouse/clock providers for deterministic tests.
    var pressedMouseButtons: () -> Int = { NSEvent.pressedMouseButtons }
    var mouseLocation: () -> NSPoint = { NSEvent.mouseLocation }
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// Reads `eventNumber` only for mouse events; AppKit throws
    /// `NSInternalInconsistencyException` if accessed on non-mouse events
    /// (such as `.appKitDefined` or `.keyDown`).
    nonisolated static func mouseEventNumber(from event: NSEvent?) -> Int? {
        guard let event else { return nil }
        switch event.type {
        case .leftMouseDown, .leftMouseUp,
             .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp:
            return event.eventNumber
        default:
            return nil
        }
    }

    init(anchor: NSButton? = nil) {
        self.anchor = anchor
        super.init()
        popover.behavior = .applicationDefined
        popover.hasFullSizeContent = true
        popover.delegate = self
    }

    var isShown: Bool { popover.isShown }

    /// Closes it while it shows, or else shows `content` under the button.
    /// Returns whether it shows now.
    @discardableResult
    func toggle(eventNumber: Int? = nil, _ content: () -> NSViewController) -> Bool {
        switch gate.actionForButtonClick(
            isPopoverShown: popover.isShown,
            isSecondaryClick: false,
            eventNumber: eventNumber,
            timestamp: now()
        ) {
        case .closePopover:
            close()
            return false
        case .ignoreAlreadyDismissed:
            return false
        case .showPopover, .showMenu:
            return show(content)
        }
    }

    /// Shows `content` under the button if not already shown.
    /// Returns whether it shows now.
    @discardableResult
    func show(_ content: () -> NSViewController) -> Bool {
        guard let anchor, !popover.isShown else { return false }
        gate.reset()
        popover.animates = true
        // Content is built on open and released on close, so the SwiftUI
        // hierarchy does not keep rendering in the background.
        popover.contentViewController = content()
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        anchor.highlight(true)

        // Defer monitor installation to the next run-loop turn so the opening
        // mouse-down event itself can never trigger an immediate outside-click close.
        removeDismissMonitors()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown else { return }
            self.anchor?.highlight(true)
            self.installDismissMonitors()
        }
        return true
    }

    /// Closes the popover synchronously so `isShown` updates immediately and
    /// rapid open/close toggles never collide with an in-flight close animation.
    func close() {
        removeDismissMonitors()
        anchor?.highlight(false)
        guard popover.isShown else { return }
        popover.animates = false
        popover.close()
    }

    func closeImmediately() {
        close()
    }

    /// Closes on a press in another app at `point` on the screen, unless the
    /// press is in the status button's menu-bar column (left to the button's
    /// own click action to toggle cleanly).
    func pressedInAnotherApp(at point: NSPoint, eventNumber: Int? = nil) {
        if isPointInAnchorColumn(point) || isPointInAnchorColumn(mouseLocation()) {
            return
        }
        closeFromOutsideInteraction(eventNumber: eventNumber)
    }

    func isPointInAnchorColumn(_ point: NSPoint) -> Bool {
        guard let anchor, let window = anchor.window else { return false }
        let button = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let union = button.union(window.frame)
        let screenFrame = window.screen?.frame
        let visibleFrame = window.screen?.visibleFrame
        let bottom = min(union.minY, visibleFrame?.maxY ?? union.minY)
        let top = max(union.maxY, screenFrame?.maxY ?? .greatestFiniteMagnitude)
        return (union.minX...union.maxX).contains(point.x) && (bottom...top).contains(point.y)
    }

    private func isWindowInsidePopover(_ window: NSWindow?) -> Bool {
        guard let window, let popoverWindow = popover.contentViewController?.view.window else {
            return false
        }
        if window === popoverWindow || window.sheetParent === popoverWindow {
            return true
        }
        return popoverWindow.childWindows?.contains(where: { $0 === window }) == true
    }

    private func isMouseEventOnAnchor(_ event: NSEvent) -> Bool {
        if let window = anchor?.window, event.window === window {
            return true
        }
        let screenPoint = event.window.map { $0.convertPoint(toScreen: event.locationInWindow) }
            ?? event.locationInWindow
        return isPointInAnchorColumn(screenPoint)
    }

    private func closeFromOutsideInteraction(eventNumber: Int?) {
        guard popover.isShown else { return }
        gate.recordDidClose(
            isMouseDownOnStatusButton: true,
            eventNumber: eventNumber,
            timestamp: now()
        )
        close()
    }

    func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        guard popover.isShown else { return event }
        switch event.type {
        case .leftMouseUp:
            // NSButton clears highlight on mouse-up after our leftMouseDown
            // open action; restore it while the popover remains shown.
            if isMouseEventOnAnchor(event) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.popover.isShown else { return }
                    self.anchor?.highlight(true)
                }
            }
            return event
        case .keyDown:
            if event.keyCode == 53,
               popover.contentViewController?.view.window?.attachedSheet == nil {
                close()
                return nil
            }
            return event
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if isWindowInsidePopover(event.window) || isMouseEventOnAnchor(event) {
                return event
            }
            closeFromOutsideInteraction(eventNumber: Self.mouseEventNumber(from: event))
            return event
        default:
            return event
        }
    }

    func handleApplicationDidResignActive() {
        guard popover.isShown else { return }
        if pressedMouseButtons() != 0 && isPointInAnchorColumn(mouseLocation()) {
            return
        }
        if pressedMouseButtons() != 0 {
            closeFromOutsideInteraction(eventNumber: nil)
        } else {
            close()
        }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        outsidePresses = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.pressedInAnotherApp(
                    at: event.locationInWindow,
                    eventNumber: Self.mouseEventNumber(from: event)
                )
            }
        }
        localEvents = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .keyDown]
        ) { [weak self] event in
            let shouldConsume = MainActor.assumeIsolated {
                self?.handleLocalEvent(event) == nil
            }
            return shouldConsume ? nil : event
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleApplicationDidResignActive()
            }
        }
    }

    private func removeDismissMonitors() {
        if let outsidePresses { NSEvent.removeMonitor(outsidePresses) }
        outsidePresses = nil
        if let localEvents { NSEvent.removeMonitor(localEvents) }
        localEvents = nil
        if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
        resignActiveObserver = nil
    }

    func popoverDidClose(_ notification: Notification) {
        anchor?.highlight(false)
        removeDismissMonitors()
        // Release the SwiftUI hierarchy (and its Metal pipeline / animations)
        // the moment the popover closes — NSPopover otherwise retains its
        // contentViewController and keeps rendering it in the background.
        popover.contentViewController = nil
        didClose()
    }

    deinit {
        if let outsidePresses { NSEvent.removeMonitor(outsidePresses) }
        if let localEvents { NSEvent.removeMonitor(localEvents) }
        if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
    }
}

/// Closes the status bar context menu on a second right-click on the status
/// item so right-clicking behaves as a toggle rather than staying open or
/// immediately reopening via AppKit's menu-dismiss right-click pass-through.
@MainActor
private final class StatusBarMenuTracker: NSObject, NSMenuDelegate {
    private let openingEventNumber: Int?
    private let isPointOnAnchor: (NSPoint) -> Bool
    private let onDismissedOnAnchor: (Int?) -> Void
    private var monitor: Any?

    init(
        openingEventNumber: Int?,
        isPointOnAnchor: @escaping (NSPoint) -> Bool,
        onDismissedOnAnchor: @escaping (Int?) -> Void
    ) {
        self.openingEventNumber = openingEventNumber
        self.isPointOnAnchor = isPointOnAnchor
        self.onDismissedOnAnchor = onDismissedOnAnchor
    }

    func menuWillOpen(_ menu: NSMenu) {
        stop()
        let mask: NSEvent.EventTypeMask = [.rightMouseDown, .leftMouseDown]
        monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self, weak menu] event in
            MainActor.assumeIsolated {
                guard let self, let menu else { return }
                let isSecondary = event.type == .rightMouseDown || event.modifierFlags.contains(.control)
                guard isSecondary else { return }
                let evNum = MenuBarPopover.mouseEventNumber(from: event)
                if let opening = self.openingEventNumber, let evNum, evNum == opening {
                    return
                }
                guard self.isPointOnAnchor(event.locationInWindow) || self.isPointOnAnchor(NSEvent.mouseLocation) else {
                    return
                }
                self.onDismissedOnAnchor(evNum)
                menu.cancelTracking()
            }
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        stop()
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

/// Pure click/dismiss coordinator for the status bar popover.
///
/// Clicking the status item while its transient popover is open delivers a
/// mouse-down (which transient dismissal sees as a click outside the popover)
/// followed by a mouse-up (which fires the status item's button action).
/// Blocking transient close on a status-button mouse-down keeps `isShown` true
/// so the button action closes it cleanly; recording `eventNumber` if macOS
/// still dismissed it on mouse-down prevents the matching mouse-up from
/// reopening it, without breaking fast re-clicks (which have a new eventNumber)
/// or slow press-and-hold clicks (which share the same eventNumber).
nonisolated struct StatusBarPopoverGate {
    enum ButtonAction: Equatable {
        case showMenu
        case showPopover
        case closePopover
        case ignoreAlreadyDismissed
    }

    static let fallbackSuppressionWindow: TimeInterval = 0.4

    private(set) var dismissedButtonEventNumber: Int?
    private(set) var dismissedWithoutEventNumberAt: TimeInterval?

    mutating func reset() {
        dismissedButtonEventNumber = nil
        dismissedWithoutEventNumberAt = nil
    }

    func shouldAllowTransientClose(isMouseDownOnStatusButton: Bool) -> Bool {
        !isMouseDownOnStatusButton
    }

    mutating func recordDidClose(
        isMouseDownOnStatusButton: Bool,
        eventNumber: Int?,
        timestamp: TimeInterval = 0
    ) {
        guard isMouseDownOnStatusButton else { return }
        if let eventNumber {
            dismissedButtonEventNumber = eventNumber
            dismissedWithoutEventNumberAt = nil
        } else {
            dismissedButtonEventNumber = nil
            dismissedWithoutEventNumberAt = timestamp
        }
    }

    mutating func actionForButtonClick(
        isPopoverShown: Bool,
        isSecondaryClick: Bool,
        eventNumber: Int?,
        timestamp: TimeInterval = 0
    ) -> ButtonAction {
        if isSecondaryClick {
            reset()
            return .showMenu
        }
        if let dismissed = dismissedButtonEventNumber {
            dismissedButtonEventNumber = nil
            dismissedWithoutEventNumberAt = nil
            if let eventNumber, eventNumber == dismissed {
                return .ignoreAlreadyDismissed
            }
        } else if let dismissedAt = dismissedWithoutEventNumberAt {
            dismissedWithoutEventNumberAt = nil
            let elapsed = timestamp - dismissedAt
            if !isPopoverShown, elapsed >= 0, elapsed <= Self.fallbackSuppressionWindow {
                return .ignoreAlreadyDismissed
            }
        }
        return isPopoverShown ? .closePopover : .showPopover
    }
}
