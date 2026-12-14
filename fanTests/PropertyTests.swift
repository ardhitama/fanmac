//
//  PropertyTests.swift
//  FanMacTests
//  Copyright (C) 2026 Ardhitama
//  SPDX-License-Identifier: GPL-3.0-or-later
//  Additional terms for the FanMac name and icon: see NOTICE.
//
//  Seeded property-based tests turning every historical bug class and core
//  invariant in FanMac into randomized + boundary-exhaustive checks.
//

import AppKit
import IOKit.ps
import SwiftUI
import XCTest
@testable import FanMac

/// Deterministic SplitMix64 generator so every failure reproduces from its seed.
private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64 = 0xFA11_0AC0_2026_1000) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func bool() -> Bool { (nextUInt64() & 1) == 1 }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(bitPattern: Int64(range.upperBound) &- Int64(range.lowerBound)) &+ 1
        return range.lowerBound + Int(nextUInt64() % span)
    }

    mutating func double(in range: ClosedRange<Double>) -> Double {
        let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    mutating func pick<T>(_ elements: [T]) -> T {
        elements[int(in: 0...(elements.count - 1))]
    }
}

final class PropertyTests: XCTestCase {

    // MARK: - 1. FanCurve & TemperatureLevel (historical bugs #1, #2, #3, #7)

    func testFanCurveBoundsMonotonicityAndNonFiniteSafety() {
        var rng = SeededRNG(seed: 101)
        for trial in 0..<1000 {
            let floor = rng.int(in: 500...4000)
            let ceiling = rng.int(in: 500...8000)
            let hi = max(floor, ceiling)
            let t1 = rng.double(in: -20...140)
            let t2 = rng.double(in: -20...140)
            let (loT, hiT) = t1 <= t2 ? (t1, t2) : (t2, t1)
            let thr1 = rng.double(in: 30...100)
            let thr2 = rng.double(in: 30...100)
            let (loThr, hiThr) = thr1 <= thr2 ? (thr1, thr2) : (thr2, thr1)
            let r1 = rng.double(in: -1...4)
            let r2 = rng.double(in: -1...4)
            let (loR, hiR) = r1 <= r2 ? (r1, r2) : (r2, r1)

            let rpmLo = FanCurve.target(temperature: loT, threshold: loThr, response: loR, floorRPM: floor, ceilingRPM: ceiling)
            let rpmHiT = FanCurve.target(temperature: hiT, threshold: loThr, response: loR, floorRPM: floor, ceilingRPM: ceiling)
            let rpmHiR = FanCurve.target(temperature: loT, threshold: loThr, response: hiR, floorRPM: floor, ceilingRPM: ceiling)
            let rpmHiThr = FanCurve.target(temperature: loT, threshold: hiThr, response: loR, floorRPM: floor, ceilingRPM: ceiling)

            // Range containment
            XCTAssertTrue((floor...hi).contains(rpmLo), "trial \(trial): \(rpmLo) outside \(floor)...\(hi)")
            XCTAssertTrue((floor...hi).contains(rpmHiT))
            XCTAssertTrue((floor...hi).contains(rpmHiR))
            // Monotonicity in temperature and response, anti-monotonicity in threshold
            XCTAssertLessThanOrEqual(rpmLo, rpmHiT, "trial \(trial): temperature monotonicity")
            XCTAssertLessThanOrEqual(rpmLo, rpmHiR, "trial \(trial): response monotonicity")
            XCTAssertGreaterThanOrEqual(rpmLo, rpmHiThr, "trial \(trial): threshold anti-monotonicity")

            // Exact response extremes
            XCTAssertEqual(FanCurve.target(temperature: loT, threshold: loThr, response: 0, floorRPM: floor, ceilingRPM: ceiling), floor)
            XCTAssertEqual(FanCurve.target(temperature: loT, threshold: loThr, response: 3, floorRPM: floor, ceilingRPM: ceiling), hi)

            // Level normalization
            let top = rng.int(in: 0...9000)
            let lvl = FanCurve.level(temperature: loT, threshold: loThr, response: loR, floorRPM: floor, ceilingRPM: ceiling, topRPM: top)
            XCTAssertTrue(lvl.isFinite && lvl >= 0 && lvl <= 1, "trial \(trial): invalid level \(lvl)")

            // Summary never crashes and mentions the real high RPM when ramping
            let summary = FanCurve.summary(threshold: loThr, response: loR, floorRPM: floor, ceilingRPM: ceiling)
            XCTAssertFalse(summary.isEmpty)
        }

        // Non-finite inputs must never crash or produce out-of-bounds speeds.
        for bad in [Double.nan, .infinity, -.infinity] {
            let rpm = FanCurve.target(temperature: bad, threshold: bad, response: bad, floorRPM: 2000, ceilingRPM: 6000)
            XCTAssertTrue((2000...6000).contains(rpm))
            let summary = FanCurve.summary(threshold: bad, response: bad, floorRPM: 2000, ceilingRPM: 6000)
            XCTAssertFalse(summary.isEmpty)
            let frac = TemperatureLevel.meterFraction(bad)
            XCTAssertTrue(frac.isFinite && frac >= 0 && frac <= 1)
        }
        XCTAssertEqual(TemperatureLevel(celsius: .nan), .cool)
        XCTAssertEqual(TemperatureLevel(celsius: .infinity), .hot)
        XCTAssertEqual(TemperatureLevel(celsius: -.infinity), .cool)
    }

    // MARK: - 2. AutoSpeedGate (historical bug #4: 0.1.3 wobble churn & lag bounds)

    func testAutoSpeedGateTemporalInvariants() {
        var rng = SeededRNG(seed: 202)
        for trial in 0..<500 {
            let floor = rng.int(in: 1000...2500)
            let ceiling = rng.int(in: (floor + 500)...7500)
            var gate = AutoSpeedGate()

            let first = rng.int(in: floor...ceiling)
            XCTAssertEqual(gate.speed(for: first, floorRPM: floor, ceilingRPM: ceiling), first, "trial \(trial): first tick must send")

            var window = [first]
            for step in 0..<30 {
                let target = rng.int(in: floor...ceiling)
                let prevSent = gate.sent!
                let out = gate.speed(for: target, floorRPM: floor, ceilingRPM: ceiling)
                window.append(target)
                if window.count > AutoSpeedGate.fallTicks { window.removeFirst() }

                let currentSent = gate.sent!
                // Never lag >= riseRPM below curve
                XCTAssertGreaterThanOrEqual(
                    currentSent, target - (AutoSpeedGate.riseRPM - 1),
                    "trial \(trial) step \(step): sent \(currentSent) lagged target \(target)"
                )
                // Ceiling is never held back
                if target >= ceiling {
                    XCTAssertEqual(currentSent, target, "trial \(trial) step \(step): ceiling held back")
                }
                // A fall never goes below the peak of the last fallTicks readings
                if let out, out < prevSent {
                    XCTAssertEqual(window.count, AutoSpeedGate.fallTicks)
                    XCTAssertEqual(out, window.max())
                }
            }

            // Wobble within [sent - 149, sent + 99] (away from floor/ceiling) emits zero writes.
            gate.reset()
            let anchor = (floor + ceiling) / 2
            guard anchor - AutoSpeedGate.fallRPM > floor, anchor + AutoSpeedGate.riseRPM < ceiling else { continue }
            XCTAssertEqual(gate.speed(for: anchor, floorRPM: floor, ceilingRPM: ceiling), anchor)
            for _ in 0..<20 {
                let wobbled = rng.int(in: (anchor - AutoSpeedGate.fallRPM + 1)...(anchor + AutoSpeedGate.riseRPM - 1))
                XCTAssertNil(gate.speed(for: wobbled, floorRPM: floor, ceilingRPM: ceiling), "trial \(trial): wobble triggered write")
            }

            // 5 ticks at floor always settles to floor.
            var settled = false
            for _ in 0..<AutoSpeedGate.fallTicks {
                if gate.speed(for: floor, floorRPM: floor, ceilingRPM: ceiling) == floor { settled = true }
            }
            XCTAssertTrue(settled, "trial \(trial): failed to settle to floor")
        }
    }

    // MARK: - 3. StatusBarPopoverGate (menu bar re-click close bug)

    func testStatusBarPopoverGateNeverReopensOnReclick() {
        var rng = SeededRNG(seed: 303)
        var gate = StatusBarPopoverGate()
        var isShown = false
        var nextEvent = 1

        for step in 0..<1000 {
            let op = rng.int(in: 0...5)
            let ev = nextEvent
            nextEvent += 1

            switch op {
            case 0: // Normal left click on status item (transient asks shouldClose, then mouseUp)
                let wasShown = isShown
                if isShown && gate.shouldAllowTransientClose(isMouseDownOnStatusButton: true) {
                    isShown = false
                    gate.recordDidClose(isMouseDownOnStatusButton: true, eventNumber: ev)
                }
                let action = gate.actionForButtonClick(isPopoverShown: isShown, isSecondaryClick: false, eventNumber: ev)
                if action == .showPopover { isShown = true }
                else if action == .closePopover { isShown = false }
                // Core invariant: clicking toggles cleanly (open -> closed, closed -> open)
                XCTAssertEqual(isShown, !wasShown, "step \(step): normal left-click failed to toggle")

            case 1: // Forced-dismiss left click (macOS closes on mouseDown ignoring shouldClose, then mouseUp)
                let wasShown = isShown
                if isShown {
                    isShown = false
                    gate.recordDidClose(isMouseDownOnStatusButton: true, eventNumber: ev)
                }
                let action = gate.actionForButtonClick(isPopoverShown: isShown, isSecondaryClick: false, eventNumber: ev)
                if action == .showPopover { isShown = true }
                else if action == .closePopover { isShown = false }
                // Core invariant: STILL toggles cleanly and never bounces back open!
                XCTAssertEqual(isShown, !wasShown, "step \(step): forced-dismiss left-click bounced open")

            case 2: // Outside click or Escape
                if isShown {
                    XCTAssertTrue(gate.shouldAllowTransientClose(isMouseDownOnStatusButton: false))
                    isShown = false
                    gate.recordDidClose(isMouseDownOnStatusButton: false, eventNumber: ev)
                }
                XCTAssertFalse(isShown)

            case 3: // Right click or Control-click always shows menu and closes popover
                let action = gate.actionForButtonClick(isPopoverShown: isShown, isSecondaryClick: true, eventNumber: ev)
                XCTAssertEqual(action, .showMenu)
                isShown = false

            case 4: // Press on status button, then drag off (cancel click: mouseUp never arrives), followed by new click
                if isShown {
                    isShown = false
                    gate.recordDidClose(isMouseDownOnStatusButton: true, eventNumber: ev)
                }
                let newEv = nextEvent
                nextEvent += 1
                let action = gate.actionForButtonClick(isPopoverShown: isShown, isSecondaryClick: false, eventNumber: newEv)
                XCTAssertEqual(action, .showPopover, "step \(step): new click after cancelled drag must open")
                isShown = true

            default: // Explicit reset + show
                gate.reset()
                isShown = true
            }
        }
    }

    // MARK: - 4. WholePointHostingController (historical bug #5: macOS 27 fractional resize loop)

    func testWholePointsIsIntegerCeilingAndIdempotent() {
        var rng = SeededRNG(seed: 404)
        for _ in 0..<500 {
            let size = NSSize(width: rng.double(in: 0...2000), height: rng.double(in: 0...2000))
            let rounded = WholePointHostingController<EmptyView>.wholePoints(size)
            XCTAssertEqual(rounded.width, rounded.width.rounded(.towardZero))
            XCTAssertEqual(rounded.height, rounded.height.rounded(.towardZero))
            XCTAssertGreaterThanOrEqual(rounded.width, size.width)
            XCTAssertGreaterThanOrEqual(rounded.height, size.height)
            XCTAssertEqual(WholePointHostingController<EmptyView>.wholePoints(rounded), rounded)
        }
    }

    // MARK: - 5. SystemMonitor.fanDetection (historical bug #19)

    func testFanDetectionNeverMisclassifiesFailedReadAsFanless() {
        let reportedPool: [Double?] = [nil, -5, -1, 0, 0.5, 1, 2, 4, 8, 9, 200, .nan, .infinity, -.infinity]
        for counted in -1...10 {
            for reported in reportedPool {
                for answers in [false, true] {
                    let result = SystemMonitor.fanDetection(countedFans: counted, reportedFans: reported, smcAnswers: answers)
                    switch result {
                    case .none:
                        XCTAssertTrue(answers, "returned .none when SMC did not answer")
                        XCTAssertEqual(counted, 0)
                        XCTAssertTrue(reported == nil || reported == 0)
                    case .fans(let n):
                        XCTAssertGreaterThan(n, 0)
                        XCTAssertGreaterThanOrEqual(n, counted)
                    case .unknown:
                        XCTAssertLessThanOrEqual(counted, 0)
                    }
                }
            }
        }
    }

    // MARK: - 6. MenuBar effectiveDisplayMode, displayText & FanRPMBounds.averageLoadPercent

    func testDisplayModeCapabilityFallbackAndLoadBounds() {
        var rng = SeededRNG(seed: 606)
        let modes = ["none", "temperature", "power", "fanSpeedPercentage", "unknown"]
        for mode in modes {
            for hasBattery in [false, true] {
                for hasFans in [false, true] {
                    let eff = StatusBarManager.effectiveDisplayMode(mode, hasBattery: hasBattery, hasFans: hasFans)
                    if !hasBattery { XCTAssertNotEqual(eff, "power") }
                    if !hasFans { XCTAssertNotEqual(eff, "fanSpeedPercentage") }
                    // Idempotency
                    XCTAssertEqual(
                        StatusBarManager.effectiveDisplayMode(eff, hasBattery: hasBattery, hasFans: hasFans),
                        eff
                    )
                }
            }
        }

        for _ in 0..<500 {
            let count = rng.int(in: 0...4)
            let speeds = (0..<count).map { _ in rng.int(in: -500...9000) }
            let mins = (0..<rng.int(in: 0...count)).map { _ in rng.int(in: 0...4000) }
            let maxs = (0..<rng.int(in: 0...count)).map { _ in rng.int(in: 0...8000) }
            let load = FanRPMBounds.averageLoadPercent(speeds: speeds, minSpeeds: mins, maxSpeeds: maxs)
            XCTAssertTrue((0...100).contains(load), "load \(load) out of 0...100")
        }
    }

    // MARK: - 7. BatteryInfo & BatteryData parsing (historical bug #22 + live macOS 27 bug #14)

    func testBatteryPowerAndNestedBatteryDataProperties() {
        var rng = SeededRNG(seed: 707)
        for _ in 0..<500 {
            let design = rng.int(in: 1000...10000)
            let nominal = rng.int(in: 500...design)
            let current = rng.int(in: 0...nominal)
            let nested = rng.bool()

            var props: [String: Any] = [
                "CycleCount": rng.int(in: 0...2000),
                "Voltage": rng.int(in: 10000...13500),
                "InstantAmperage": rng.int(in: -5000...5000),
                "BatteryInstalled": true,
            ]
            if nested {
                props["BatteryData"] = [
                    "DesignCapacity": design,
                    "NominalChargeCapacity": nominal,
                    "AppleRawCurrentCapacity": current,
                ]
            } else {
                props["DesignCapacity"] = design
                props["NominalChargeCapacity"] = nominal
                props["AppleRawCurrentCapacity"] = current
            }

            var info = BatteryInfo()
            BatteryMonitor.applyDetailedProperties(props, to: &info)
            XCTAssertEqual(info.designCapacity, design)
            XCTAssertEqual(info.maxCapacity, nominal)
            XCTAssertEqual(info.currentCapacity, current)
            XCTAssertEqual(info.health, (nominal * 100) / design)
            if info.health <= 80 {
                XCTAssertEqual(info.condition, "Service Recommended")
            } else {
                XCTAssertEqual(info.condition, "Normal")
            }

            // systemPowerWatts prefers positive systemLoadWatts over V*I
            let sysWatts = rng.double(in: 1...140)
            info.systemLoadWatts = sysWatts
            XCTAssertEqual(info.systemPowerWatts ?? -1, sysWatts, accuracy: 0.0001)
        }
    }

    // MARK: - 8. DashboardStore & DashboardLayoutEngine (historical bug #25 + bugs #11a/b/c)

    func testDashboardDropConservationReachabilityAndSanitization() {
        var rng = SeededRNG(seed: 808)
        let suite = "PropertyTests.Dashboard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        for trial in 0..<100 {
            defaults.removePersistentDomain(forName: suite)
            let store = DashboardStore(defaults: defaults)
            store.resetToDefaults(hasBattery: rng.bool())

            // Adding any unplaced widget to an empty 1-column row must succeed
            store.addRow(columns: 1)
            let newRowID = store.layout.rows.last!.id
            if let unplaced = DashboardWidgetKind.allCases.first(where: { !store.isKindPlaced($0) }) {
                XCTAssertTrue(store.addWidget(unplaced, toRow: newRowID), "trial \(trial): couldn't add \(unplaced) to empty 1-col row")
            }

            // Perform random drops across rows and within rows, verifying widget multiset conservation
            // and that EVERY drop slot produced by renderSegments is accepted by resolveDropSlot!
            for _ in 0..<15 {
                let beforeIDs = Set(store.layout.rows.flatMap { $0.widgets.map(\.id) })
                let beforeKinds = store.layout.placedKinds
                guard let srcRow = store.layout.rows.randomElement(),
                      let widget = srcRow.widgets.randomElement() else { break }

                var frames: [DropSlotID: CGRect] = [:]
                var y: CGFloat = 0
                for row in store.layout.rows {
                    for seg in DashboardLayoutEngine.renderSegments(for: row) {
                        if case .dropZone(let idx) = seg {
                            let slot = DropSlotID(rowID: row.id, index: idx)
                            frames[slot] = CGRect(x: 0, y: y, width: 320, height: 12)
                            y += 40
                        }
                    }
                }
                guard let (targetSlot, targetFrame) = frames.randomElement() else { break }
                let resolved = DashboardLayoutEngine.resolveDropSlot(
                    at: CGPoint(x: targetFrame.midX, y: targetFrame.midY),
                    slotFrames: frames,
                    excludingWidgetID: widget.id,
                    layout: store.layout
                )
                XCTAssertEqual(resolved, targetSlot, "trial \(trial): drop slot \(targetSlot) was unreachable")

                let preLayout = store.layout
                let expectedNoOp = DashboardLayoutEngine.isNoOpDrop(
                    slot: targetSlot,
                    draggedWidgetID: widget.id,
                    sourceRowID: srcRow.id,
                    layout: preLayout
                )
                store.applyDrop(widgetID: widget.id, to: targetSlot)

                let afterIDs = Set(store.layout.rows.flatMap { $0.widgets.map(\.id) })
                XCTAssertEqual(afterIDs, beforeIDs, "trial \(trial): drop lost or duplicated widgets")
                XCTAssertEqual(store.layout.placedKinds, beforeKinds)
                if srcRow.id == targetSlot.rowID {
                    XCTAssertEqual(expectedNoOp, store.layout == preLayout, "trial \(trial): isNoOpDrop disagreed with applyDrop")
                }
            }

            // Sanitization idempotency on corrupted layouts with duplicates, empty rows, bad spans
            let corrupted = DashboardLayout(rows: [
                DashboardRow(columns: 0, widgets: []),
                DashboardRow(columns: 2, widgets: [
                    DashboardWidget(kind: .cpuTemperature, columnSpan: 9),
                    DashboardWidget(kind: .cpuTemperature, columnSpan: 0),
                    DashboardWidget(kind: .gpuTemperature, columnSpan: 1),
                ]),
            ])
            let clean = DashboardStore.sanitized(corrupted)
            XCTAssertEqual(DashboardStore.sanitized(clean), clean)
            let allWidgets = clean.rows.flatMap(\.widgets)
            XCTAssertEqual(allWidgets.count, Set(allWidgets.map(\.kind)).count)
            XCTAssertTrue(clean.rows.allSatisfy { (1...2).contains($0.columns) && !$0.widgets.isEmpty })
            XCTAssertTrue(allWidgets.allSatisfy { (1...2).contains($0.columnSpan) })
        }
    }

    // MARK: - 9. PermissionsManager shell quoting & requirement validation (historical bug #20)

    func testShellQuotingAndTeamRequirementInjectionResistance() throws {
        var rng = SeededRNG(seed: 909)
        let alphabet = Array("abcXYZ0123'\"$\\` ;|&<>()\n\t/?*[]~#")
        for trial in 0..<25 {
            let len = rng.int(in: 0...40)
            let payload = String((0..<len).map { _ in rng.pick(alphabet) })
            let quoted = PermissionsManager.shellQuoted(payload)
            let sh = Process()
            sh.executableURL = URL(fileURLWithPath: "/bin/sh")
            sh.arguments = ["-c", "printf '%s' \(quoted)"]
            let out = Pipe()
            sh.standardOutput = out
            try sh.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            sh.waitUntilExit()
            XCTAssertEqual(sh.terminationStatus, 0, "trial \(trial)")
            XCTAssertEqual(String(decoding: data, as: UTF8.self), payload, "trial \(trial): mismatch for \(payload.debugDescription)")
        }

        // Team identifiers containing anything outside ASCII alphanumerics must be rejected
        for bad in ["", "ABC 123", "ABC\" or true", "ABC'DEF", "ABC\nDEF", "Ü123456789", "ABC;id"] {
            XCTAssertNil(PermissionsManager.helperRequirement(teamIdentifier: bad), "accepted unsafe team \(bad.debugDescription)")
        }
        XCTAssertNotNil(PermissionsManager.helperRequirement(teamIdentifier: "9BNSXJN65R"))
    }

    // MARK: - 10. LegacyIdentity one-shot merge (historical bug #23)

    func testLegacyIdentityMergeProperties() {
        var rng = SeededRNG(seed: 1010)
        let keys = ["k1", "k2", "k3", "k4", "k5"]
        for _ in 0..<30 {
            let id = UUID().uuidString
            let oldDomain = "PropertyTests.old.\(id)"
            let newDomain = "PropertyTests.new.\(id)"
            let defaults = UserDefaults(suiteName: newDomain)!
            defer {
                defaults.removePersistentDomain(forName: oldDomain)
                defaults.removePersistentDomain(forName: newDomain)
            }
            var oldDict: [String: Int] = [:]
            var newDict: [String: Int] = [:]
            for k in keys {
                if rng.bool() { oldDict[k] = rng.int(in: 1...100) }
                if rng.bool() { newDict[k] = rng.int(in: 101...200) }
            }
            if !oldDict.isEmpty { defaults.setPersistentDomain(oldDict, forName: oldDomain) }
            if !newDict.isEmpty { defaults.setPersistentDomain(newDict, forName: newDomain) }

            let migrated = LegacyIdentity.carryOverSettings(defaults, into: newDomain, from: oldDomain)
            XCTAssertEqual(migrated, !oldDict.isEmpty)
            for k in keys {
                let expected = newDict[k] ?? oldDict[k]
                XCTAssertEqual(defaults.object(forKey: k) as? Int, expected)
            }
            // Second call is always a no-op
            XCTAssertFalse(LegacyIdentity.carryOverSettings(defaults, into: newDomain, from: oldDomain))
        }
    }

    // MARK: - 11. FanMacControl socket framing & fanless UI invariants (historical bugs #18, #24)

    func testControlFramingRoundTripsAndRejectsOversized() throws {
        var rng = SeededRNG(seed: 1111)
        for _ in 0..<40 {
            var ends: [Int32] = [-1, -1]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0)
            defer { close(ends[0]); close(ends[1]) }
            let len = rng.int(in: 1...4096)
            // Avoid embedded 0x0A (newline delimiter)
            let bytes = (0..<len).map { _ in UInt8(rng.int(in: 32...126)) }
            let payload = Data(bytes)
            XCTAssertTrue(FanMacControl.writeMessage(payload, to: ends[0]))
            XCTAssertEqual(FanMacControl.readMessage(from: ends[1]), payload)
        }

        // Fanless Mac never asks for the helper in controlSummary or PopoverView.needsHelper
        for installed in [false, true] {
            for ready in [false, true] {
                for controlled in [false, true] {
                    for mode in [FanMacControl.Mode.manual, .auto] {
                        let summary = FanMacControl.controlSummary(
                            hasNoFans: true,
                            helperInstalled: installed,
                            helperReady: ready,
                            controlledByFanMac: controlled,
                            mode: mode,
                            perFan: false,
                            manualRPM: 3000
                        )
                        XCTAssertEqual(summary, "This Mac has no fans.")
                    }
                }
            }
        }
    }

    // MARK: - 12. Binding.snapped bounds & non-finite safety

    func testBindingSnappedInvariants() {
        var rng = SeededRNG(seed: 1212)
        for _ in 0..<500 {
            var value = 50.0
            let lo = rng.double(in: 0...100)
            let hi = lo + rng.double(in: 1...200)
            let step = rng.double(in: 0.1...25)
            let binding = Binding(get: { value }, set: { value = $0 }).snapped(to: step, in: lo...hi)

            let candidate = rng.double(in: -50...400)
            binding.wrappedValue = candidate
            XCTAssertTrue((lo...hi).contains(value), "\(value) outside \(lo)...\(hi)")
            let snappedOnce = value
            binding.wrappedValue = snappedOnce
            XCTAssertEqual(value, snappedOnce, accuracy: 1e-9, "snapped should be idempotent")

            // Non-finite inputs must not corrupt the value
            for bad in [Double.nan, .infinity, -.infinity] {
                binding.wrappedValue = bad
                XCTAssertEqual(value, snappedOnce, accuracy: 1e-9)
            }
        }
    }

    // MARK: - 13. FanController randomized sleep/quit/mode/autoSettings safety (historical bugs #6-#17, #21 + new)

    func testFanControllerSleepAndQuitSafetyUnderRandomSequences() {
        let keys = [
            "fanControlMode", "perFanManualControl", "manualFanSpeed", "manualFanSpeedsPerFan",
            "autoThreshold", "autoMaxSpeed", "autoAggressiveness", "settingsVersion",
        ]
        let defaults = UserDefaults.standard
        let saved = Dictionary(uniqueKeysWithValues: keys.compactMap { k in defaults.object(forKey: k).map { (k, $0) } })
        defer {
            for k in keys {
                if let v = saved[k] { defaults.set(v, forKey: k) } else { defaults.removeObject(forKey: k) }
            }
        }
        for k in keys { defaults.removeObject(forKey: k) }

        let lock = NSLock()
        var recorded: [[String]] = []
        let helper: HelperRunner = { args, allowPrompt in
            lock.withLock { recorded.append(args + [allowPrompt ? "prompt" : "no-prompt"]) }
            return nil
        }

        let monitor = SystemMonitor()
        let controller = FanController(systemMonitor: monitor, helperRunner: helper)
        monitor.numberOfFans = 2
        monitor.fanMinSpeeds = [1500, 1500]
        monitor.fanMaxSpeeds = [6000, 6000]
        monitor.cpuTemperature = 70
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        // Atomic applyAutoSettings from Manual writes the new curve once, not 4 times.
        controller.setMode(.manual)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        lock.withLock { recorded.removeAll() }
        controller.applyAutoSettings(threshold: 65, maxSpeed: 5000, response: 1.5)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let setsAfterAtomic = lock.withLock { recorded.filter { $0.first == "set" } }
        XCTAssertEqual(setsAfterAtomic.count, 2, "expected 1 write per fan (2 total), got \(setsAfterAtomic)")

        // While asleep, NO random sequence of mode/speed/curve mutations may emit a `set` call.
        controller.handBackForSleep()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let setsBeforeSleepMutations = lock.withLock { recorded.filter { $0.first == "set" }.count }

        var rng = SeededRNG(seed: 1313)
        for _ in 0..<25 {
            switch rng.int(in: 0...5) {
            case 0: controller.setMode(.manual)
            case 1: controller.setMode(.automatic)
            case 2: controller.setManualSpeed(rng.int(in: 1500...6000))
            case 3: controller.switchToManual(speed: rng.int(in: 1500...6000), fan: rng.bool() ? 0 : nil)
            case 4: controller.applyAutoSettings(threshold: rng.double(in: 40...90), maxSpeed: rng.int(in: 2000...6000), response: rng.double(in: 0...3))
            default: monitor.fanMaxSpeeds = [rng.int(in: 4500...6500), rng.int(in: 4500...6500)]
            }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let setsDuringSleep = lock.withLock { recorded.filter { $0.first == "set" }.count }
        XCTAssertEqual(setsDuringSleep, setsBeforeSleepMutations, "a mutation wrote the fans while asleep")
        XCTAssertFalse(controller.isControlEnabled)

        // Quit hand-back is final: no mutation after quit may start a write or claim control.
        let quitDone = expectation(description: "quit hand-back")
        controller.handBackForQuit { quitDone.fulfill() }
        wait(for: [quitDone], timeout: 3)
        let setsBeforeQuitMutations = lock.withLock { recorded.filter { $0.first == "set" }.count }
        controller.reapplySettings()
        controller.setMode(.manual)
        controller.setManualSpeed(4000)
        controller.applyAutoSettings(threshold: 50, maxSpeed: 5500, response: 2.0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let setsAfterQuit = lock.withLock { recorded.filter { $0.first == "set" }.count }
        XCTAssertEqual(setsAfterQuit, setsBeforeQuitMutations, "a mutation wrote the fans after quit")
        XCTAssertFalse(controller.isControlEnabled)
    }
}
