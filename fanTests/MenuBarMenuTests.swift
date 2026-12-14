//
//  MenuBarMenuTests.swift
//  fanTests
//  Copyright (C) 2026 Ardhitama
//  SPDX-License-Identifier: GPL-3.0-or-later
//  Additional terms for the FanMac name and icon: see NOTICE.
//

import XCTest
@testable import FanMac

final class MenuBarMenuTests: XCTestCase {
    /// The menu bar item's menu, on a right or Control-click, holds the
    /// popover's actions and ends with Quit FanMac on ⌘Q.
    /// Each item runs its own action.
    func testTheMenuEndsWithQuitFanMac() throws {
        let manager = StatusBarManager()
        var ran: [String] = []
        manager.onOpenSettings = { ran.append("settings") }
        manager.onHideIcon = { ran.append("hide") }
        manager.onQuitApp = { ran.append("quit") }

        let menu = manager.contextMenu()
        XCTAssertEqual(menu.items.map { $0.isSeparatorItem ? "—" : $0.title },
                       ["Edit Widgets", "—", "Settings…", "Hide Menu Bar Icon", "—", "Quit FanMac"])
        XCTAssertEqual(menu.items.map(\.keyEquivalent), ["", "", ",", "", "", "q"])
        let quit = try XCTUnwrap(menu.items.last)
        XCTAssertEqual(quit.keyEquivalentModifierMask, .command)
        XCTAssertEqual(menu.items[2].keyEquivalentModifierMask, .command)

        // Edit Widgets opens the popover, which needs the menu bar item.
        for item in menu.items.dropFirst() where !item.isSeparatorItem {
            let action = try XCTUnwrap(item.action, item.title)
            XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: item), item.title)
        }
        XCTAssertEqual(ran, ["settings", "hide", "quit"])
    }

    /// Edit Widgets is there only while the popover shows widgets to arrange.
    func testEditWidgetsNeedsTheWidgets() {
        let manager = StatusBarManager()
        var canEdit = false
        manager.canEditWidgets = { canEdit }
        XCTAssertEqual(manager.contextMenu().items.first?.isEnabled, false)
        canEdit = true
        XCTAssertEqual(manager.contextMenu().items.first?.isEnabled, true)
        // The menu keeps the other items available either way.
        canEdit = false
        XCTAssertTrue(manager.contextMenu().items.filter { !$0.isSeparatorItem }.dropFirst().allSatisfy(\.isEnabled))
    }

    /// Re-clicking the status bar item while its transient popover is open
    /// must close the popover and keep it closed, rather than closing on
    /// mouse-down and reopening on mouse-up.
    func testReclickingOpenStatusBarClosesPopoverInsteadOfReopening() {
        var gate = StatusBarPopoverGate()
        // Transient dismissal must NOT preemptively close on a status-button mouse-down.
        XCTAssertFalse(gate.shouldAllowTransientClose(isMouseDownOnStatusButton: true))
        XCTAssertTrue(gate.shouldAllowTransientClose(isMouseDownOnStatusButton: false))

        // Normal path: popover stays shown on mouse-down, mouse-up closes it.
        XCTAssertEqual(
            gate.actionForButtonClick(isPopoverShown: true, isSecondaryClick: false, eventNumber: 42),
            .closePopover
        )

        // Forced-dismiss fallback: even if macOS dismissed on mouse-down (event 43),
        // the matching mouse-up (event 43) must NOT reopen it.
        gate.recordDidClose(isMouseDownOnStatusButton: true, eventNumber: 43)
        XCTAssertEqual(
            gate.actionForButtonClick(isPopoverShown: false, isSecondaryClick: false, eventNumber: 43),
            .ignoreAlreadyDismissed
        )
        // A fast subsequent click (event 44) immediately reopens the popover.
        XCTAssertEqual(
            gate.actionForButtonClick(isPopoverShown: false, isSecondaryClick: false, eventNumber: 44),
            .showPopover
        )
    }

    /// Mirrors Cleven's `ClevenMenuBarPopover` click contract:
    /// - clicking the item toggles the popover and highlights the button while open,
    /// - re-clicking the item (including anywhere in its menu-bar column above/below
    ///   the button on a notched display) closes it for good instead of reopening it,
    /// - pressing in another app elsewhere, or clicking another of FanMac's windows,
    ///   closes the popover and releases its contentViewController.
    @MainActor
    func testAClickOnTheItemClosesItsPopoverForGood() {
        _ = NSApplication.shared

        func makeWindow(at frame: NSRect) -> NSWindow {
            let window = NSWindow(
                contentRect: frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            return window
        }

        func dispatchEvents(for seconds: TimeInterval) {
            let end = Date(timeIntervalSinceNow: seconds)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
            }
        }

        let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 863)
        let barY = min(screen.maxY - 30, visible.maxY + 4)
        let bar = makeWindow(at: NSRect(x: screen.midX, y: barY, width: 40, height: 24))
        let elsewhere = makeWindow(at: NSRect(x: screen.midX + 140, y: screen.midY, width: 120, height: 80))
        let item = NSButton(frame: bar.contentView!.bounds)
        bar.contentView!.addSubview(item)

        let popover = MenuBarPopover(anchor: item)
        popover.mouseLocation = { .zero }
        defer {
            popover.closeImmediately()
            bar.close()
            elsewhere.close()
        }

        let onItem = bar.convertToScreen(item.convert(item.bounds, to: nil))
        var nextEventNumber = 10

        func clickItem() {
            let ev = nextEventNumber
            nextEventNumber += 1
            popover.pressedInAnotherApp(at: NSPoint(x: onItem.midX, y: onItem.midY), eventNumber: ev)
            popover.toggle(eventNumber: ev) {
                let content = NSViewController()
                content.view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
                return content
            }
            dispatchEvents(for: 0.05)
        }

        // Rapid alternating toggle: open -> close -> open -> close.
        clickItem()
        XCTAssertTrue(popover.isShown, "a click on the item opens it")
        XCTAssertTrue(item.cell?.isHighlighted == true, "the item stays highlighted while open")

        clickItem()
        XCTAssertFalse(popover.isShown, "a re-click on the item closes it immediately")
        XCTAssertFalse(item.cell?.isHighlighted == true, "closing clears the item highlight")
        XCTAssertNil(popover.popover.contentViewController, "closing releases popover content")

        clickItem()
        XCTAssertTrue(popover.isShown, "a third click reopens it cleanly")

        // Above the button, toward the top edge of the screen's menu bar.
        let topOfBar = min(onItem.maxY + 4, (bar.screen?.frame.maxY ?? onItem.maxY + 4))
        popover.pressedInAnotherApp(at: NSPoint(x: onItem.midX, y: topOfBar))
        XCTAssertTrue(popover.isShown, "a press above the button in its menu bar column is the item's")

        // Below the button inside a tall notched menu bar (down to visibleFrame.maxY).
        let bottomOfBar = min(onItem.minY, bar.screen?.visibleFrame.maxY ?? onItem.minY)
        popover.pressedInAnotherApp(at: NSPoint(x: onItem.midX, y: bottomOfBar))
        XCTAssertTrue(popover.isShown, "a press at the bottom of the item's menu bar column is the item's")

        // Beside the button in another app closes it.
        popover.pressedInAnotherApp(at: NSPoint(x: onItem.maxX + 40, y: onItem.midY), eventNumber: 200)
        XCTAssertFalse(popover.isShown, "a press in another app closes it")

        // A click in another of FanMac's own windows closes it via local monitor.
        clickItem()
        XCTAssertTrue(popover.isShown)
        if let click = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 60, y: 40),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: elsewhere.windowNumber,
            context: nil,
            eventNumber: 201,
            clickCount: 1,
            pressure: 1
        ) {
            _ = popover.handleLocalEvent(click)
        }
        XCTAssertFalse(popover.isShown, "a click in another of FanMac's windows closes it")

        // Pressing Escape closes the popover and consumes the key event.
        clickItem()
        XCTAssertTrue(popover.isShown)
        if let escape = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ) {
            XCTAssertNil(popover.handleLocalEvent(escape), "Escape should be consumed when closing popover")
        }
        XCTAssertFalse(popover.isShown, "Escape closes the popover")
    }

    /// Guarding `eventNumber` to mouse events prevents an ObjC
    /// `NSInternalInconsistencyException` on macOS when the status button is
    /// activated with a non-mouse current event (e.g. keyboard or `.appKitDefined`).
    func testMouseEventNumberSafelyHandlesNonMouseEvents() throws {
        let mouseDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 1,
            windowNumber: 0,
            context: nil,
            eventNumber: 99,
            clickCount: 1,
            pressure: 1
        ))
        XCTAssertEqual(MenuBarPopover.mouseEventNumber(from: mouseDown), 99)

        let keyDown = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 1,
            windowNumber: 0,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: 49
        ))
        XCTAssertNil(MenuBarPopover.mouseEventNumber(from: keyDown))

        let kitDefined = try XCTUnwrap(NSEvent.otherEvent(
            with: .appKitDefined,
            location: .zero,
            modifierFlags: [],
            timestamp: 1,
            windowNumber: 0,
            context: nil,
            subtype: 4,
            data1: 0,
            data2: 0
        ))
        XCTAssertNil(MenuBarPopover.mouseEventNumber(from: kitDefined))
        XCTAssertNil(MenuBarPopover.mouseEventNumber(from: nil))
    }

    /// When FanMac is active, clicking the status bar icon can trigger transient
    /// dismissal via deactivation (where `NSApp.currentEvent` is not a mouse-down).
    /// `popoverShouldClose` must still block dismissal while the mouse is physically
    /// pressed in the anchor's column, and even if AppKit forces close without an
    /// `eventNumber`, the matching button-up must not reopen the popover.
    @MainActor
    func testActiveAppDeactivationWhilePressingStatusButtonDoesNotReopen() {
        _ = NSApplication.shared

        let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 863)
        let barY = min(screen.maxY - 30, visible.maxY + 4)
        let bar = NSWindow(
            contentRect: NSRect(x: screen.midX, y: barY, width: 40, height: 24),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        bar.isReleasedWhenClosed = false
        bar.orderFrontRegardless()
        defer { bar.close() }

        let item = NSButton(frame: bar.contentView!.bounds)
        bar.contentView!.addSubview(item)
        let onItem = bar.convertToScreen(item.convert(item.bounds, to: nil))

        let popover = MenuBarPopover(anchor: item)
        popover.popover.animates = false
        defer { popover.closeImmediately() }

        var fakeButtons = 0
        var fakeLocation = NSPoint.zero
        var fakeTime: TimeInterval = 100.0
        popover.pressedMouseButtons = { fakeButtons }
        popover.mouseLocation = { fakeLocation }
        popover.now = { fakeTime }

        func makeContent() -> NSViewController {
            let vc = NSViewController()
            vc.view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
            return vc
        }

        XCTAssertTrue(popover.toggle(makeContent))
        XCTAssertTrue(popover.isShown)

        // Deactivation while pressing inside the status button column must NOT close
        // before the button's own toggle runs.
        fakeButtons = 1
        fakeLocation = NSPoint(x: onItem.midX, y: onItem.midY)
        popover.handleApplicationDidResignActive()
        XCTAssertTrue(
            popover.isShown,
            "resigning active while pressing the status item must leave closing to the button toggle"
        )

        // Button toggle closes it cleanly.
        XCTAssertFalse(popover.toggle(eventNumber: 54, makeContent))
        XCTAssertFalse(popover.isShown)

        // Reopen, then simulate Cmd+Tab (no mouse button pressed) -> closes immediately
        // without suppressing the next click.
        XCTAssertTrue(popover.toggle(eventNumber: 55, makeContent))
        XCTAssertTrue(popover.isShown)
        fakeButtons = 0
        fakeLocation = NSPoint(x: onItem.midX, y: onItem.midY)
        popover.handleApplicationDidResignActive()
        XCTAssertFalse(popover.isShown)
        XCTAssertTrue(popover.toggle(eventNumber: 56, makeContent))
        XCTAssertTrue(popover.isShown)

        // Even if an outside press closes on the exact same eventNumber before
        // the button action runs, the matching toggle must NOT reopen the popover.
        fakeButtons = 1
        fakeLocation = NSPoint(x: onItem.maxX + 60, y: onItem.midY)
        popover.pressedInAnotherApp(at: fakeLocation, eventNumber: 57)
        XCTAssertFalse(popover.isShown)

        fakeButtons = 0
        fakeTime = 100.01
        XCTAssertFalse(
            popover.toggle(eventNumber: 57, makeContent),
            "same-event toggle after outside monitor close must not reopen"
        )
        XCTAssertFalse(popover.isShown)

        // A subsequent click with a new eventNumber reopens cleanly.
        fakeTime = 100.1
        XCTAssertTrue(popover.toggle(eventNumber: 58, makeContent))
        XCTAssertTrue(popover.isShown)
    }

    /// Re-delivered secondary clicks after right-clicking the status icon to
    /// close its context menu must be suppressed so right-click toggles cleanly.
    func testRightClickMenuGateSuppressesRedeliveredDismissClick() {
        var gate = StatusBarPopoverGate()
        // First right-click opens the menu.
        XCTAssertEqual(
            gate.actionForButtonClick(isPopoverShown: false, isSecondaryClick: false, eventNumber: 10, timestamp: 100.0),
            .showPopover
        )
        // Second right-click (event 11) dismisses the open menu on the anchor;
        // if AppKit re-delivers event 11, it must not reopen the menu.
        gate.recordDidClose(isMouseDownOnStatusButton: true, eventNumber: 11, timestamp: 101.0)
        XCTAssertEqual(
            gate.actionForButtonClick(isPopoverShown: false, isSecondaryClick: false, eventNumber: 11, timestamp: 101.01),
            .ignoreAlreadyDismissed
        )
        // Third right-click (event 12) opens the menu again immediately.
        XCTAssertEqual(
            gate.actionForButtonClick(isPopoverShown: false, isSecondaryClick: false, eventNumber: 12, timestamp: 101.1),
            .showPopover
        )
        // Even without an eventNumber on close, an immediate re-delivery within
        // the fallback window is suppressed, while a later click reopens.
        gate.recordDidClose(isMouseDownOnStatusButton: true, eventNumber: nil, timestamp: 102.0)
        XCTAssertEqual(
            gate.actionForButtonClick(isPopoverShown: false, isSecondaryClick: false, eventNumber: 13, timestamp: 102.05),
            .ignoreAlreadyDismissed
        )
        XCTAssertEqual(
            gate.actionForButtonClick(isPopoverShown: false, isSecondaryClick: false, eventNumber: 14, timestamp: 102.5),
            .showPopover
        )
    }

    /// Regression test for `right click -> left click -> left click`:
    /// firing `showMenu()` on `rightMouseUp` (never synchronously inside a
    /// `mouseDown` tracking loop) ensures dismissing the context menu with a
    /// left click leaves `NSStatusBarButton` ready to handle the very next
    /// left click without eating it.
    @MainActor
    func testRightClickThenLeftClickLeavesButtonReadyForNextLeftClick() throws {
        _ = NSApplication.shared

        final class Harness: NSObject {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            var leftClicks = 0
            var menuOpened = 0

            override init() {
                super.init()
                guard let button = item.button else { return }
                button.title = "FanMacTest"
                button.target = self
                button.action = #selector(clicked(_:))
                button.sendAction(on: [.leftMouseDown, .rightMouseUp])
            }

            @objc func clicked(_ sender: NSButton) {
                let event = NSApp.currentEvent
                if event?.type == .rightMouseUp {
                    menuOpened += 1
                    let menu = NSMenu()
                    menu.addItem(withTitle: "Item", action: nil, keyEquivalent: "")
                    item.menu = menu
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                        guard let self, let window = self.item.button?.window else { return }
                        let now = ProcessInfo.processInfo.systemUptime
                        if let down = NSEvent.mouseEvent(
                            with: .leftMouseDown, location: NSPoint(x: 10, y: 10), modifierFlags: [],
                            timestamp: now, windowNumber: window.windowNumber, context: nil,
                            eventNumber: 202, clickCount: 1, pressure: 1
                        ), let up = NSEvent.mouseEvent(
                            with: .leftMouseUp, location: NSPoint(x: 10, y: 10), modifierFlags: [],
                            timestamp: now + 0.01, windowNumber: window.windowNumber, context: nil,
                            eventNumber: 202, clickCount: 1, pressure: 0
                        ) {
                            NSApp.postEvent(down, atStart: false)
                            NSApp.postEvent(up, atStart: false)
                        }
                    }
                    item.button?.performClick(nil)
                    item.menu = nil
                } else {
                    leftClicks += 1
                }
            }
        }

        let harness = Harness()
        defer { NSStatusBar.system.removeStatusItem(harness.item) }

        func pump(_ duration: TimeInterval) {
            let end = Date(timeIntervalSinceNow: duration)
            while Date() < end {
                if let event = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
            }
        }

        func sendPair(_ downType: NSEvent.EventType, _ upType: NSEvent.EventType, eventNumber: Int, window: NSWindow) {
            let now = ProcessInfo.processInfo.systemUptime
            if let down = NSEvent.mouseEvent(
                with: downType, location: NSPoint(x: 10, y: 10), modifierFlags: [],
                timestamp: now, windowNumber: window.windowNumber, context: nil,
                eventNumber: eventNumber, clickCount: 1, pressure: 1
            ), let up = NSEvent.mouseEvent(
                with: upType, location: NSPoint(x: 10, y: 10), modifierFlags: [],
                timestamp: now + 0.01, windowNumber: window.windowNumber, context: nil,
                eventNumber: eventNumber, clickCount: 1, pressure: 0
            ) {
                NSApp.postEvent(down, atStart: false)
                NSApp.postEvent(up, atStart: false)
            }
        }

        pump(0.05)
        let window = try XCTUnwrap(harness.item.button?.window)

        // 1. Right click opens the menu; the scheduled left click #1 closes it.
        sendPair(.rightMouseDown, .rightMouseUp, eventNumber: 201, window: window)
        pump(0.25)
        XCTAssertEqual(harness.menuOpened, 1)

        // 2. Next left click (#2) must reach the button action immediately.
        sendPair(.leftMouseDown, .leftMouseUp, eventNumber: 203, window: window)
        pump(0.1)
        XCTAssertEqual(harness.leftClicks, 1, "first left click after closing right-click menu must not be eaten")

        // 3. Another left click (#3) toggles cleanly too.
        sendPair(.leftMouseDown, .leftMouseUp, eventNumber: 204, window: window)
        pump(0.1)
        XCTAssertEqual(harness.leftClicks, 2)
    }
}
