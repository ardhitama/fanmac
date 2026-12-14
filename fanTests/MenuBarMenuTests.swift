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
        popover.popover.animates = false
        defer {
            popover.closeImmediately()
            bar.close()
            elsewhere.close()
        }

        let onItem = bar.convertToScreen(item.convert(item.bounds, to: nil))

        func clickItem() {
            popover.pressedInAnotherApp(at: NSPoint(x: onItem.midX, y: onItem.midY))
            dispatchEvents(for: 0.15)
            popover.toggle {
                let content = NSViewController()
                content.view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
                return content
            }
            dispatchEvents(for: 0.15)
        }

        clickItem()
        XCTAssertTrue(popover.isShown, "a click on the item opens it")
        XCTAssertTrue(item.cell?.isHighlighted == true, "the item stays highlighted while open")

        clickItem()
        dispatchEvents(for: 0.25)
        XCTAssertFalse(popover.isShown, "a re-click on the item closes it for good")
        XCTAssertFalse(item.cell?.isHighlighted == true, "closing clears the item highlight")
        XCTAssertNil(popover.popover.contentViewController, "closing releases popover content")

        clickItem()
        XCTAssertTrue(popover.isShown)
        // Above the button, toward the top edge of the screen's menu bar.
        let topOfBar = min(onItem.maxY + 4, (bar.screen?.frame.maxY ?? onItem.maxY + 4))
        popover.pressedInAnotherApp(at: NSPoint(x: onItem.midX, y: topOfBar))
        dispatchEvents(for: 0.15)
        XCTAssertTrue(popover.isShown, "a press above the button in its menu bar column is the item's")

        // Below the button inside a tall notched menu bar (down to visibleFrame.maxY).
        let bottomOfBar = min(onItem.minY, bar.screen?.visibleFrame.maxY ?? onItem.minY)
        popover.pressedInAnotherApp(at: NSPoint(x: onItem.midX, y: bottomOfBar))
        dispatchEvents(for: 0.15)
        XCTAssertTrue(popover.isShown, "a press at the bottom of the item's menu bar column is the item's")

        // Beside the button in another app closes it.
        popover.pressedInAnotherApp(at: NSPoint(x: onItem.maxX + 40, y: onItem.midY))
        dispatchEvents(for: 0.25)
        XCTAssertFalse(popover.isShown, "a press in another app closes it")

        // A click in another of FanMac's own windows closes it via transient behaviour.
        clickItem()
        XCTAssertTrue(popover.isShown)
        if let click = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 60, y: 40),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: elsewhere.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ) {
            NSApp.postEvent(click, atStart: false)
        }
        dispatchEvents(for: 0.25)
        XCTAssertFalse(popover.isShown, "a click in another of FanMac's windows closes it")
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

        // Simulate deactivation dismissal while the mouse is pressed inside the status button column.
        fakeButtons = 1
        fakeLocation = NSPoint(x: onItem.midX, y: onItem.midY)
        XCTAssertFalse(
            popover.popoverShouldClose(popover.popover),
            "transient close must be blocked while pressing the status item"
        )

        // Pressing elsewhere allows transient close.
        fakeLocation = NSPoint(x: onItem.maxX + 50, y: onItem.midY)
        XCTAssertTrue(popover.popoverShouldClose(popover.popover))

        // No mouse button pressed (e.g. Escape / Cmd+Tab) allows transient close even if cursor hovers on icon.
        fakeButtons = 0
        fakeLocation = NSPoint(x: onItem.midX, y: onItem.midY)
        XCTAssertTrue(popover.popoverShouldClose(popover.popover))

        // Forced-dismiss fallback without an eventNumber (e.g. .appKitDefined while pressing anchor):
        // the matching button-up shortly after must NOT reopen the popover.
        fakeButtons = 1
        fakeLocation = NSPoint(x: onItem.midX, y: onItem.midY)
        popover.popover.close()
        XCTAssertFalse(popover.isShown)

        fakeButtons = 0
        fakeTime = 100.08
        XCTAssertFalse(
            popover.toggle(eventNumber: 55, makeContent),
            "matching mouse-up after forced deactivation close must not reopen"
        )
        XCTAssertFalse(popover.isShown)

        // A subsequent click reopens cleanly.
        fakeTime = 100.2
        XCTAssertTrue(popover.toggle(eventNumber: 56, makeContent))
        XCTAssertTrue(popover.isShown)
    }
}
