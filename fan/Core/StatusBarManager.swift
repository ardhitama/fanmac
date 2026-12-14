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
            self.startRefreshTimer()
        }
    }

    private func startRefreshTimer() {
        guard refreshTimer == nil else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.refreshDisplay()
        }
        RunLoop.current.add(refreshTimer!, forMode: .common)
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

        // A click opens the popover; a right or Control-click, the menu.
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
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
            self.startRefreshTimer()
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
            self?.displayMode = mode
            self?.updateDisplay()
        }
    }
    
    /// Power changes between fan readings, and only the open popover reads
    /// the battery otherwise, so Power in the menu bar reads it here.
    func refreshDisplay() {
        if displayMode == "power" {
            BatteryMonitor.shared.updateBatteryInfo()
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
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
        } else {
            togglePopover(eventNumber: MenuBarPopover.mouseEventNumber(from: event))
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

    private func showMenu() {
        menuBarPopover?.closeImmediately()
        // Shown as the item's own menu, so the menu bar places it and shows
        // the item pressed, as it does every other item's.
        guard let statusItem else { return }
        statusItem.menu = contextMenu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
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
        // Active, the app gives the popover the keyboard, and the transient
        // behaviour closes it as the app resigns; the popover's own monitor
        // closes it when the system keeps another app in front.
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

/// The menu bar item's popover, shown from the item's button: a click
/// anywhere else closes it, as every menu bar item's does, and so does a
/// click on the item itself.
@MainActor
final class MenuBarPopover: NSObject, NSPopoverDelegate {
    /// Its content reaches under the arrow, so the content's frost fills the
    /// arrow too.
    let popover = NSPopover()
    /// What happens once it has closed, however it closed.
    var didClose: () -> Void = {}
    /// The button it shows from, which shows pressed while it's open.
    weak var anchor: NSButton?
    /// Closes it on a press in another app, while it's open.
    private var outsidePresses: Any?
    /// True while `close()` / `closeImmediately()` drives closure, so a stale
    /// `NSApp.currentEvent` cannot block an explicit close.
    private var isClosingProgrammatically = false
    /// Guards local transient dismissal when FanMac itself is active.
    private var gate = StatusBarPopoverGate()
    /// Injectable mouse/clock providers for deterministic tests of active-app dismissal.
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
        popover.behavior = .transient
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
        // Content is built on open and released on close, so the SwiftUI
        // hierarchy does not keep rendering in the background.
        popover.contentViewController = content()
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        anchor.highlight(true)
        // A transient popover closes on a click elsewhere only while its app is
        // active, and activation is the system's to grant: the app in front may
        // keep it, so a click in another app would leave the popover open.
        // A click anywhere else closes it, as every menu bar item's does; one
        // in FanMac's own windows still reaches the transient behaviour. A
        // global event's location is on the screen.
        stopWatchingOutsidePresses()
        outsidePresses = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.pressedInAnotherApp(at: event.locationInWindow) }
        }
        return true
    }

    func close() {
        guard popover.isShown else { return }
        isClosingProgrammatically = true
        popover.performClose(nil)
        isClosingProgrammatically = false
    }

    func closeImmediately() {
        guard popover.isShown else { return }
        isClosingProgrammatically = true
        popover.close()
        isClosingProgrammatically = false
    }

    /// Closes it on a press another app took at `point` on the screen, unless
    /// the press is on the button. The menu bar draws the button outside this
    /// app, so the button's own press arrives as another app's: it would close
    /// the popover, and the button's click would then open it again. The
    /// button's click closes it instead. The menu bar takes a press as the
    /// button's anywhere in its column, from the menu bar's bottom (below the
    /// button on a display with a notch) to the screen's top.
    func pressedInAnotherApp(at point: NSPoint) {
        if isPointInAnchorColumn(point) { return }
        close()
    }

    func isPointInAnchorColumn(_ point: NSPoint) -> Bool {
        guard let anchor, let window = anchor.window else { return false }
        let button = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screenFrame = window.screen?.frame
        let visibleFrame = window.screen?.visibleFrame
        let bottom = min(button.minY, visibleFrame?.maxY ?? button.minY)
        let top = max(button.maxY, screenFrame?.maxY ?? .greatestFiniteMagnitude)
        return (button.minX...button.maxX).contains(point.x) && (bottom...top).contains(point.y)
    }

    private func isMouseDownEventOnAnchor(_ event: NSEvent?) -> Bool {
        guard let event,
              event.type == .leftMouseDown || event.type == .rightMouseDown
        else { return false }
        if let window = anchor?.window, event.window === window {
            return true
        }
        let screenPoint = event.window.map { $0.convertPoint(toScreen: event.locationInWindow) }
            ?? event.locationInWindow
        return isPointInAnchorColumn(screenPoint)
    }

    private func isPressingAnchor(_ event: NSEvent?) -> Bool {
        if isMouseDownEventOnAnchor(event) {
            return true
        }
        // When FanMac is active, clicking the status bar icon can trigger
        // transient dismissal via app deactivation (NSApp.currentEvent is
        // .appKitDefined, nil, or a stale event from clicking inside the
        // popover) while the mouse button is physically down in the status
        // item's column.
        return pressedMouseButtons() != 0 && isPointInAnchorColumn(mouseLocation())
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        if isClosingProgrammatically { return true }
        return gate.shouldAllowTransientClose(isMouseDownOnStatusButton: isPressingAnchor(NSApp.currentEvent))
    }

    func popoverDidClose(_ notification: Notification) {
        let event = NSApp.currentEvent
        if !isClosingProgrammatically, isPressingAnchor(event) {
            // Only bind to eventNumber when NSApp.currentEvent itself is the
            // anchor mouse-down; otherwise a stale mouse event (e.g. mouseUp
            // from clicking inside the popover) would record the wrong number.
            let eventNumber = isMouseDownEventOnAnchor(event) ? Self.mouseEventNumber(from: event) : nil
            gate.recordDidClose(
                isMouseDownOnStatusButton: true,
                eventNumber: eventNumber,
                timestamp: now()
            )
        }
        anchor?.highlight(false)
        stopWatchingOutsidePresses()
        // Release the SwiftUI hierarchy (and its Metal pipeline / animations)
        // the moment the popover closes — NSPopover otherwise retains its
        // contentViewController and keeps rendering it in the background.
        popover.contentViewController = nil
        didClose()
    }

    private func stopWatchingOutsidePresses() {
        if let outsidePresses { NSEvent.removeMonitor(outsidePresses) }
        outsidePresses = nil
    }

    deinit {
        if let outsidePresses { NSEvent.removeMonitor(outsidePresses) }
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
