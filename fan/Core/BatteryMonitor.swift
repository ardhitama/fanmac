//
//  BatteryMonitor.swift
//  FanMac
//  Copyright (C) 2026 Ardhitama
//  SPDX-License-Identifier: GPL-3.0-or-later
//  Additional terms for the FanMac name and icon: see NOTICE.
//
//  Battery and power information using IOKit
//

import Foundation
import IOKit.ps
import Combine

/// Whether the Mac reports a battery or is a desktop-style power profile.
enum DevicePowerProfile: String, Equatable {
    case battery
    case desktop
}

struct BatteryInfo: Equatable {
    var percentage: Int = 0
    var isCharging: Bool = false
    var isPluggedIn: Bool = false
    var cycleCount: Int = 0
    var health: Int = 100  // Maximum capacity %
    var condition: String = "Normal"
    var temperature: Double? = nil  // in Celsius
    var voltage: Double? = nil  // in Volts
    var amperage: Int? = nil  // in mA (negative = discharging)
    var timeRemaining: Int? = nil  // minutes
    var designCapacity: Int? = nil  // mAh
    var maxCapacity: Int? = nil  // mAh (actual current max)
    var currentCapacity: Int? = nil  // mAh
    var systemLoadWatts: Double? = nil  // whole Mac, from the battery's power telemetry
    var adapterWatts: Int? = nil  // the connected adapter's rating

    var formattedTimeRemaining: String? {
        guard let time = timeRemaining, time > 0 else { return nil }
        let hours = time / 60
        let minutes = time % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }
    
    // Power in Watts (calculated from voltage and amperage)
    var powerWatts: Double? {
        guard let voltage = voltage, let amp = amperage else { return nil }
        // voltage is in V, amperage in mA
        // Power = V * A = V * (mA/1000)
        return abs(voltage * Double(amp) / 1000.0)
    }

    /// What the whole Mac draws. The battery's own power is zero while the
    /// adapter carries the load, so it stands in only where the battery reports
    /// no telemetry, as on Intel Macs.
    var systemPowerWatts: Double? {
        if let systemLoadWatts, systemLoadWatts > 0 { return systemLoadWatts }
        if let powerWatts, powerWatts > 0.01 { return powerWatts }
        return nil
    }

    /// `SystemLoad` from the battery's `PowerTelemetryData`, in mW: the whole
    /// Mac's draw, from the adapter or the battery.
    static func systemLoadWatts(telemetry: [String: Any]?) -> Double? {
        guard let load = telemetry?["SystemLoad"] as? Int, load > 0 else { return nil }
        return Double(load) / 1000
    }
}

class BatteryMonitor: ObservableObject {
    static let shared = BatteryMonitor()
    
    @Published var batteryInfo = BatteryInfo()
    @Published var hasBattery = false

    /// Derived profile for adaptive UI (popover widgets, status bar fallbacks).
    var devicePowerProfile: DevicePowerProfile {
        hasBattery ? .battery : .desktop
    }
    
    private var timer: Timer?
    /// Cached `AppleSmartBattery` IORegistry service handle to avoid repeating
    /// `IOServiceGetMatchingService` on every poll.
    private var smartBatteryService: io_service_t = 0
    
    init() {
        updateBatteryInfo()
    }
    
    func startMonitoring() {
        timer?.invalidate()
        updateBatteryInfo()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.updateBatteryInfo()
        }
        timer?.tolerance = 2.5
        RunLoop.current.add(timer!, forMode: .common)
    }
    
    func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    private func cachedSmartBatteryService() -> io_service_t {
        if smartBatteryService != 0 {
            return smartBatteryService
        }
        smartBatteryService = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("AppleSmartBattery")
        )
        return smartBatteryService
    }

    /// Lightweight power-only read for `"power"` menu-bar mode: skips the
    /// `IOPSCopyPowerSourcesInfo` (`powerd` XPC) round-trip and reads only the
    /// telemetry/voltage/current keys from the cached `AppleSmartBattery` handle.
    func refreshSystemPower() {
        guard hasBattery else { return }
        let service = cachedSmartBatteryService()
        guard service != 0 else {
            updateBatteryInfo()
            return
        }
        func prop(_ key: CFString) -> Any? {
            IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        var updated = batteryInfo
        if let telemetry = prop("PowerTelemetryData" as CFString) as? [String: Any] {
            updated.systemLoadWatts = BatteryInfo.systemLoadWatts(telemetry: telemetry)
        }
        if let voltage = prop("Voltage" as CFString) as? Int {
            updated.voltage = Double(voltage) / 1000.0
        }
        if let amperage = prop("InstantAmperage" as CFString) ?? prop("Amperage" as CFString) {
            if let uint64Val = amperage as? UInt64 {
                updated.amperage = Int(Int64(bitPattern: uint64Val))
            } else if let int64Val = amperage as? Int64 {
                updated.amperage = Int(int64Val)
            } else if let nsNumber = amperage as? NSNumber {
                updated.amperage = Int(nsNumber.int64Value)
            }
        }
        if batteryInfo != updated {
            batteryInfo = updated
        }
    }
    
    /// Reads the battery and publishes it at once: the popover builds its
    /// dashboard in the same run loop turn that first creates this monitor, and
    /// a late `hasBattery` gave a new laptop the desktop's default layout.
    func updateBatteryInfo() {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as Array
        let descriptions = sources.compactMap {
            IOPSGetPowerSourceDescription(snapshot, $0 as CFTypeRef).takeUnretainedValue() as? [String: Any]
        }
        guard let info = Self.internalBattery(in: descriptions) else {
            if hasBattery { hasBattery = false }
            return
        }

        var newInfo = BatteryInfo()

        // Basic info from IOPowerSources
        if let capacity = info[kIOPSCurrentCapacityKey] as? Int {
            newInfo.percentage = capacity
        }

        if let isCharging = info[kIOPSIsChargingKey] as? Bool {
            newInfo.isCharging = isCharging
        }

        if let powerSource = info[kIOPSPowerSourceStateKey] as? String {
            newInfo.isPluggedIn = (powerSource == kIOPSACPowerValue)
        }

        if let timeToEmpty = info[kIOPSTimeToEmptyKey] as? Int, timeToEmpty > 0 {
            newInfo.timeRemaining = timeToEmpty
        } else if let timeToFull = info[kIOPSTimeToFullChargeKey] as? Int, timeToFull > 0 {
            newInfo.timeRemaining = timeToFull
        }

        // Get detailed info from IORegistry
        getDetailedBatteryInfo(&newInfo)

        if batteryInfo != newInfo { batteryInfo = newInfo }
        if !hasBattery { hasBattery = true }
    }

    /// The Mac's own battery among its power sources. A UPS plugged into a
    /// desktop Mac is a power source too, but not a battery FanMac can read.
    static func internalBattery(in sources: [[String: Any]]) -> [String: Any]? {
        sources.first { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }
    }

    private func getDetailedBatteryInfo(_ info: inout BatteryInfo) {
        // Read only the needed properties from the cached service handle
        // (copying all properties with IORegistryEntryCreateCFProperties
        // serializes huge PortControllerInfo and IOReportLegend blobs and is ~3x slower).
        let service = cachedSmartBatteryService()
        guard service != 0 else { return }

        func prop(_ key: CFString) -> Any? {
            IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }

        var props: [String: Any] = [:]
        // BatteryData holds all four capacity keys in one call on modern macOS.
        if let bd = prop("BatteryData" as CFString) as? [String: Any] {
            props["BatteryData"] = bd
        } else {
            for key in ["DesignCapacity", "NominalChargeCapacity", "AppleRawMaxCapacity", "AppleRawCurrentCapacity"] {
                if let v = prop(key as CFString) { props[key] = v }
            }
        }
        let scalarKeys: [CFString] = [
            "CycleCount" as CFString,
            "Temperature" as CFString,
            "Voltage" as CFString,
            "InstantAmperage" as CFString,
            "PowerTelemetryData" as CFString,
            "BatteryInstalled" as CFString,
            "PermanentFailureStatus" as CFString,
        ]
        for key in scalarKeys {
            if let v = prop(key) { props[key as String] = v }
        }
        if props["InstantAmperage"] == nil, let v = prop("Amperage" as CFString) {
            props["Amperage"] = v
        }
        if info.isPluggedIn, let v = prop("AdapterDetails" as CFString) {
            props["AdapterDetails"] = v
        }

        Self.applyDetailedProperties(props, to: &info)
    }

    /// Applies `AppleSmartBattery` IORegistry properties. Newer macOS versions
    /// move capacity keys (`DesignCapacity`, `NominalChargeCapacity`, etc.)
    /// into the nested `BatteryData` dictionary, so both locations are checked.
    static func applyDetailedProperties(_ props: [String: Any], to info: inout BatteryInfo) {
        let batteryData = props["BatteryData"] as? [String: Any]
        func intProperty(_ key: String) -> Int? {
            (props[key] as? Int) ?? (batteryData?[key] as? Int)
        }

        if let cycleCount = intProperty("CycleCount") {
            info.cycleCount = cycleCount
        }
        if let designCap = intProperty("DesignCapacity") {
            info.designCapacity = designCap
        }
        if let nominalCap = intProperty("NominalChargeCapacity") ?? intProperty("AppleRawMaxCapacity") {
            info.maxCapacity = nominalCap
            if let designCap = info.designCapacity, designCap > 0 {
                info.health = max(0, (nominalCap * 100) / designCap)
            }
        }
        if let rawCurrentCap = intProperty("AppleRawCurrentCapacity") {
            info.currentCapacity = rawCurrentCap
        }
        if let temp = props["Temperature"] as? Int {
            // deciKelvin (0.1 K units, e.g., 3060 = 306.0 K = 32.85 °C)
            info.temperature = (Double(temp) / 10.0) - 273.15
        }
        if let voltage = props["Voltage"] as? Int {
            info.voltage = Double(voltage) / 1000.0
        }
        if let amperage = props["InstantAmperage"] ?? props["Amperage"] {
            if let uint64Val = amperage as? UInt64 {
                info.amperage = Int(Int64(bitPattern: uint64Val))
            } else if let int64Val = amperage as? Int64 {
                info.amperage = Int(int64Val)
            } else if let nsNumber = amperage as? NSNumber {
                info.amperage = Int(nsNumber.int64Value)
            }
        }

        info.systemLoadWatts = BatteryInfo.systemLoadWatts(
            telemetry: props["PowerTelemetryData"] as? [String: Any]
        )
        if info.isPluggedIn,
           let adapter = props["AdapterDetails"] as? [String: Any],
           let watts = adapter["Watts"] as? Int, watts > 0 {
            info.adapterWatts = watts
        }

        if let installed = props["BatteryInstalled"] as? Bool, !installed {
            info.condition = "Not Installed"
        } else if let permanentFailure = props["PermanentFailureStatus"] as? Int, permanentFailure != 0 {
            info.condition = "Service Battery"
        } else if info.health <= 80 {
            info.condition = "Service Recommended"
        } else {
            info.condition = "Normal"
        }
    }
    
    deinit {
        stopMonitoring()
        if smartBatteryService != 0 {
            IOObjectRelease(smartBatteryService)
            smartBatteryService = 0
        }
    }
}
