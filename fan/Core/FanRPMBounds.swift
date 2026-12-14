//
//  FanRPMBounds.swift
//  FanMac
//  Copyright (C) 2026 Ardhitama
//  SPDX-License-Identifier: GPL-3.0-or-later
//  Additional terms for the FanMac name and icon: see NOTICE.
//
//  Central RPM limits for SMC reads, UI sliders, and writes.
//

import Foundation

/// Hardware fan RPM bounds used when SMC keys are missing or before telemetry arrives.
nonisolated enum FanRPMBounds {
    /// Absolute write ceiling clamp.
    static let absoluteWriteMaxRPM = 8000

    static let absoluteWriteMinRPM = 500

    /// When `F%dMn` cannot be read, assume a quiet floor consistent with prior app behavior.
    static let fallbackMinWhenSMCUnreadable = 1000

    /// When `F%dMx` cannot be read, use a conservative Apple Silicon ceiling.
    static let fallbackMaxWhenSMCUnreadable = 5200

    /// Mean fan utilization in `0...100` across fans using each fan's SMC min/max span.
    /// Shared by the menu bar and popover so both always report the same load percentage.
    static func averageLoadPercent(
        speeds: [Int],
        minSpeeds: [Int],
        maxSpeeds: [Int],
        fallbackCurrentSpeed: Int = 0
    ) -> Int {
        guard !speeds.isEmpty else {
            let ref = maxSpeeds.max() ?? fallbackMaxWhenSMCUnreadable
            guard ref > 0 else { return 0 }
            return min(100, max(0, Int(round(Double(fallbackCurrentSpeed) / Double(ref) * 100))))
        }
        var sum = 0.0
        var count = 0
        for i in 0..<speeds.count {
            let mn = i < minSpeeds.count ? minSpeeds[i] : (minSpeeds.first ?? fallbackMinWhenSMCUnreadable)
            guard i < maxSpeeds.count else { continue }
            let mx = maxSpeeds[i]
            guard mx > mn else { continue }
            let p = Double(speeds[i] - mn) / Double(mx - mn)
            sum += min(1.0, max(0.0, p))
            count += 1
        }
        guard count > 0 else {
            let ref = maxSpeeds.max() ?? fallbackMaxWhenSMCUnreadable
            guard ref > 0 else { return 0 }
            let peak = speeds.max() ?? 0
            return min(100, max(0, Int(round(Double(peak) / Double(ref) * 100))))
        }
        return Int(min(100, max(0, round(sum / Double(count) * 100))))
    }
}
