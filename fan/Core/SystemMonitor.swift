//
//  SystemMonitor.swift
//  FanMac
//  Copyright (C) 2026 Ardhitama
//  SPDX-License-Identifier: GPL-3.0-or-later
//  Additional terms for the FanMac name and icon: see NOTICE.
//
//  Reads temperatures, fan speeds and fan limits from the SMC, without
//  privileges. Writes go through the root helper (FanController).
//

import Foundation
import Combine
import IOKit

// MARK: - SMC Types (Compatible with actual Apple SMC)

private typealias SMCBytes = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                               UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                               UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                               UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)

// SMC key as 4-character code (FourCharCode)
private func fourCharCodeFrom(_ string: String) -> UInt32 {
    var result: UInt32 = 0
    for (index, char) in string.utf8.prefix(4).enumerated() {
        result |= UInt32(char) << (8 * (3 - index))
    }
    return result
}

// SMC Version structure
private struct SMCKeyData_vers_t {
    var major: UInt8 = 0
    var minor: UInt8 = 0
    var build: UInt8 = 0
    var reserved: UInt8 = 0
    var release: UInt16 = 0
}

// SMC Limit Data
private struct SMCKeyData_pLimitData_t {
    var version: UInt16 = 0
    var length: UInt16 = 0
    var cpuPLimit: UInt32 = 0
    var gpuPLimit: UInt32 = 0
    var memPLimit: UInt32 = 0
}

// SMC Key Info structure
private struct SMCKeyData_keyInfo_t {
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
}

// Main SMC structure - must match kernel's SMCParamStruct exactly
private struct SMCParamStruct {
    var key: UInt32 = 0
    var vers = SMCKeyData_vers_t()
    var pLimitData = SMCKeyData_pLimitData_t()
    var keyInfo = SMCKeyData_keyInfo_t()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: SMCBytes = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
}

// SMC selector (kSMCUserClientOpen = 0, kSMCHandleYPCEvent = 2, etc.)
private let KERNEL_INDEX_SMC: UInt32 = 2

// SMC commands
private let SMC_CMD_READ_BYTES: UInt8 = 5
private let SMC_CMD_READ_KEYINFO: UInt8 = 9
/// SMC firmware status byte when a key does not exist on this Mac.
private let SMC_RESULT_KEY_NOT_FOUND: UInt8 = 0x84

private enum CachedKeyInfo {
    case found(SMCKeyData_keyInfo_t)
    case absent
}

// MARK: - System Monitor Class

class SystemMonitor: ObservableObject {
    @Published var cpuTemperature: Double?
    @Published var gpuTemperature: Double?
    @Published var fanSpeeds: [Int] = []
    @Published var fanMinSpeeds: [Int] = []
    @Published var fanMaxSpeeds: [Int] = []
    /// Each fan's SMC mode: 1 while FanMac holds it, 0 or 3 while macOS
    /// does; nil where the Mac has no mode key.
    @Published var fanModes: [Int?] = []
    /// Each fan's SMC target speed (F%dTg) in RPM; nil where it can't be read.
    @Published var fanTargets: [Int?] = []
    @Published var numberOfFans: Int = 0
    /// The SMC answers and reports no fans, as on a MacBook Air. While the
    /// fans can't be read, this stays false and detection tries again; if
    /// fans turn up later, it goes back to false.
    @Published var hasNoFans = false
    @Published var isMonitoring = false
    @Published var hasAccess = false
    @Published var lastError: String?
    
    /// Called on the main thread after each completed sensor poll, so the menu
    /// bar icon can refresh without running its own independent polling timer.
    var onReadingsUpdated: (() -> Void)?
    
    private var smcConnection: io_connect_t = 0
    private var monitoringTimer: Timer?
    private var fanDetectionRetry: DispatchWorkItem?
    /// Seconds between sensor reads; the Settings refresh slider stores it.
    static let monitoringIntervalRange: ClosedRange<TimeInterval> = 0.5...5.0
    static let defaultMonitoringInterval: TimeInterval = 2.0
    static let monitoringIntervalKey = "monitoringInterval"
    private var monitoringInterval: TimeInterval {
        let saved = UserDefaults.standard.double(forKey: Self.monitoringIntervalKey)
        guard saved > 0 else { return Self.defaultMonitoringInterval }
        return min(Self.monitoringIntervalRange.upperBound, max(Self.monitoringIntervalRange.lowerBound, saved))
    }
    private var keyInfoCache: [UInt32: CachedKeyInfo] = [:]
    /// Dense list of sensors confirmed present on this Mac (populated on the
    /// first poll on `smcQueue`), avoiding repeated dictionary lookups and
    /// absent-key skips on every subsequent tick.
    private var activeCPUSensors: [(keyCode: UInt32, keyInfo: SMCKeyData_keyInfo_t)]?
    private var activeGPUSensors: [(keyCode: UInt32, keyInfo: SMCKeyData_keyInfo_t)]?
    /// Serializes all SMC reads and the state they mutate (`keyInfoCache`,
    /// `lastGPUTemp`). Running detectFans() on the caller's thread while
    /// updateReadings() filled the cache on a global queue raced on the
    /// Dictionary and crashed the app at launch.
    private let smcQueue = DispatchQueue(label: "com.fanmac.smc-read", qos: .userInitiated)
    
    // Precomputed FourCharCodes avoid String formatting and UTF-8 hashing on every poll.
    // Apple Silicon die sensors: P/E-core clusters (Tp**/Te**) for CPU, Tg** for
    // GPU. The exact suffixes vary by chip (M1-M5), so we probe a generous set;
    // missing keys are cached as absent on 0x84 (kSMCKeyNotFound). Per-core sensors
    // report ~1-2°C when their core is gated/idle, so callers take the hottest
    // plausible reading, never the first that parses.
    private static let cpuTempKeyCodes = [
        "Te05", "Te0L", "Te0P", "Te0S",
        "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0T", "Tp0X",
        "Tp0b", "Tp0f", "Tp0j", "Tp0n", "Tp0r", "Tp0v", "Tp0z",
        "Tp19", "Tp1d", "Tp1f", "Tp1h", "Tp1n", "Tp1p", "Tp1t", "Tp1v",
    ].map(fourCharCodeFrom)
    private static let gpuTempKeyCodes = ["Tg05", "Tg0D", "Tg0L", "Tg0T", "Tg0V", "Tg0f", "Tg0j", "Tg1f", "Tg1j"].map(fourCharCodeFrom)

    private struct FanKeyCodes {
        let actual: UInt32
        let min: UInt32
        let max: UInt32
        let target: UInt32
        let modeUpper: UInt32
        let modeLower: UInt32
    }
    private static let fanKeyCodes: [FanKeyCodes] = (0..<8).map { i in
        FanKeyCodes(
            actual: fourCharCodeFrom("F\(i)Ac"),
            min: fourCharCodeFrom("F\(i)Mn"),
            max: fourCharCodeFrom("F\(i)Mx"),
            target: fourCharCodeFrom("F\(i)Tg"),
            modeUpper: fourCharCodeFrom("F\(i)Md"),
            modeLower: fourCharCodeFrom("F\(i)md")
        )
    }
    private static let fNumKeyCode = fourCharCodeFrom("FNum")
    private static let hashKeyCode = fourCharCodeFrom("#KEY")

    // GPU die sensors power-gate when the GPU goes idle: every Tg** key stops
    // reading at once, so a naive aggregate snaps to nil and the UI flickers
    // between a number and "--". Hold the last good value for a short window to
    // ride over those gaps; after it, report nil honestly (GPU genuinely idle).
    private var lastGPUTemp: Double?
    private var lastGPUTempAt: TimeInterval = -.infinity
    private let gpuTempHoldWindow: TimeInterval = 8.0
    /// Whether this Mac uses lowercase `F%dmd` (M5) instead of `F%dMd`. Read on `smcQueue`.
    private var usesLowercaseFanModeKey: Bool?
    /// The last value each fan key read, by FourCharCode. Read on `smcQueue`.
    private var lastGoodFanValues: [UInt32: Int] = [:]

    init() {
        // Try to connect on init
        _ = openSMCConnection()
    }
    
    deinit {
        stopMonitoring()
        closeSMCConnection()
    }
    
    // MARK: - SMC Connection Management
    
    private func openSMCConnection() -> Bool {
        if smcConnection != 0 {
            hasAccess = true
            return true
        }
        
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else {
            lastError = "AppleSMC service not found"
            hasAccess = false
            return false
        }
        
        defer { IOObjectRelease(service) }
        
        let result = IOServiceOpen(service, mach_task_self_, 0, &smcConnection)
        
        if result == kIOReturnSuccess {
            hasAccess = true
            lastError = nil
            return true
        } else {
            let errorString = describeIOReturn(result)
            lastError = "Failed to open SMC connection: \(errorString)"
            hasAccess = false
            return false
        }
    }
    
    private func closeSMCConnection() {
        if smcConnection != 0 {
            IOServiceClose(smcConnection)
            smcConnection = 0
        }
    }
    
    private func describeIOReturn(_ result: IOReturn) -> String {
        switch Int32(bitPattern: UInt32(result)) {
        case kIOReturnSuccess: return "Success"
        case kIOReturnError: return "General error"
        case kIOReturnNoMemory: return "No memory"
        case kIOReturnNoResources: return "No resources"
        case kIOReturnBadArgument: return "Bad argument"
        case kIOReturnNotPrivileged: return "Not privileged (needs root)"
        case kIOReturnNotOpen: return "Not open"
        case kIOReturnNotFound: return "Not found"
        case kIOReturnNotReadable: return "Not readable"
        case kIOReturnNotWritable: return "Not writable"
        default: return "Error code: \(result)"
        }
    }
    
    // MARK: - Monitoring Control
    
    func startMonitoring() {
        guard openSMCConnection() else {
            print("SMC: Cannot start monitoring - no connection")
            return
        }
        
        stopMonitoring()
        isMonitoring = true

        // Counts the fans, then takes the first reading. A reading covers only
        // the fans already counted, so one taken before the count would carry
        // no fan speeds or limits, and FanMac couldn't take the fans until the
        // timer's first tick.
        detectFans()

        // Start periodic timer
        DispatchQueue.main.async { [weak self] in
            self?.scheduleTimer()
        }
    }

    private func scheduleTimer() {
        monitoringTimer?.invalidate()
        let interval = monitoringInterval
        monitoringTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.updateReadings()
        }
        // Allow macOS timer coalescing so idle wakeups align with system ticks.
        monitoringTimer?.tolerance = interval * 0.25
        RunLoop.current.add(monitoringTimer!, forMode: .common)
    }

    /// Saves the refresh interval and, while monitoring, reschedules reads at it.
    func setMonitoringInterval(_ seconds: TimeInterval) {
        UserDefaults.standard.set(seconds, forKey: Self.monitoringIntervalKey)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isMonitoring else { return }
            self.scheduleTimer()
        }
    }
    
    func stopMonitoring() {
        monitoringTimer?.invalidate()
        monitoringTimer = nil
        fanDetectionRetry?.cancel()
        fanDetectionRetry = nil
        isMonitoring = false
    }
    
    // MARK: - Fan Detection
    
    private func detectFans() {
        smcQueue.async { [weak self] in
            guard let self = self else { return }
            var count = 0
            for i in 0..<Self.fanKeyCodes.count {
                if self.readSMCValue(keyCode: Self.fanKeyCodes[i].actual) != nil {
                    count += 1
                } else {
                    break
                }
            }
            // The SMC's own count tells a Mac without fans from a failed read,
            // and catches a speed that failed to read and ended the count early.
            let reportedFans = self.readSMCValue(keyCode: Self.fNumKeyCode)
            let smcAnswers = count > 0 || self.readSMCValue(keyCode: Self.hashKeyCode) != nil

            DispatchQueue.main.async {
                self.applyFanDetection(
                    Self.fanDetection(countedFans: count, reportedFans: reportedFans, smcAnswers: smcAnswers)
                )
                self.updateReadings()
            }
        }
    }

    /// Detection runs until it finds fans: soon after a failed read, and now
    /// and then on a Mac without fans, since a failed read can pass for one.
    func applyFanDetection(_ detection: FanDetection) {
        switch detection {
        case .fans(let n):
            numberOfFans = n
            hasNoFans = false
            print("SMC: Detected \(n) fan(s)")
        case .none:
            numberOfFans = 0
            if !hasNoFans { print("SMC: This Mac has no fans") }
            hasNoFans = true
            scheduleFanDetectionRetry(after: 30)
        case .unknown:
            print("SMC: Couldn't read the fans; trying again in 2 seconds")
            scheduleFanDetectionRetry(after: 2)
        }
    }

    private func scheduleFanDetectionRetry(after seconds: TimeInterval) {
        fanDetectionRetry?.cancel()
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.isMonitoring else { return }
            self.detectFans()
        }
        fanDetectionRetry = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: retry)
    }

    enum FanDetection: Equatable {
        case fans(Int)
        /// The Mac has no fans.
        case none
        /// A read failed; try again.
        case unknown
    }

    /// Fans are counted by their speed keys. None counted means a Mac without
    /// fans only when the SMC answers and doesn't report fans either.
    static func fanDetection(countedFans: Int, reportedFans: Double?, smcAnswers: Bool) -> FanDetection {
        guard countedFans >= 0 else { return .unknown }
        if countedFans > 0 {
            // A fan past the first one whose speed didn't read stopped the
            // count; the helper takes fan numbers up to FNum, so trust it.
            if let reported = reportedFans, reported.isFinite, Int(exactly: reported).map({ $0 > countedFans && $0 <= 8 }) == true {
                return .fans(Int(reported))
            }
            return .fans(countedFans)
        }
        guard smcAnswers, (reportedFans ?? 0) == 0 else { return .unknown }
        return .none
    }
    
    // MARK: - Reading Updates
    
    private func updateReadings() {
        let fanCount = min(self.numberOfFans, Self.fanKeyCodes.count)
        smcQueue.async { [weak self] in
            guard let self = self else { return }
            
            // Read temperatures — hottest plausible Apple Silicon die sensor so
            // a gated ~2°C core never wins over the real cluster temperature.
            let cpuTemp = self.hottestTemperature(
                candidateKeyCodes: Self.cpuTempKeyCodes,
                activeCache: &self.activeCPUSensors
            )
            var gpuTemp = self.hottestTemperature(
                candidateKeyCodes: Self.gpuTempKeyCodes,
                activeCache: &self.activeGPUSensors
            )

            // Smooth over brief GPU power-gating so the readout doesn't flicker.
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if let g = gpuTemp {
                self.lastGPUTemp = g
                self.lastGPUTempAt = nowUptime
            } else if nowUptime - self.lastGPUTempAt < self.gpuTempHoldWindow {
                gpuTemp = self.lastGPUTemp
            }
            
            // Read fan data
            var speeds: [Int] = []
            var minSpeeds: [Int] = []
            var maxSpeeds: [Int] = []
            var modes: [Int?] = []
            var targets: [Int?] = []
            speeds.reserveCapacity(fanCount)
            minSpeeds.reserveCapacity(fanCount)
            maxSpeeds.reserveCapacity(fanCount)
            modes.reserveCapacity(fanCount)
            targets.reserveCapacity(fanCount)
            
            for i in 0..<fanCount {
                let keys = Self.fanKeyCodes[i]
                modes.append(self.readFanMode(keys))
                targets.append(self.readSMCInteger(keyCode: keys.target))
                // A placeholder keeps each fan's speed in its own place.
                speeds.append(self.readFanValueHoldingLast(keyCode: keys.actual) ?? 0)
                // Fan hardware limits (F%dMn, F%dMx) are constant once read;
                // caching them avoids 2*N redundant SMC kernel traps per poll
                // and eliminates intermittent Apple Silicon limit-read glitches.
                minSpeeds.append(self.readFanLimitCached(keyCode: keys.min) ?? FanRPMBounds.fallbackMinWhenSMCUnreadable)
                // Placeholder (-1): resolved below using peer fans or `FanRPMBounds`.
                maxSpeeds.append(self.readFanLimitCached(keyCode: keys.max) ?? -1)
            }

            /// If some `F%dMx` reads failed, reuse the highest successfully read maximum before falling back.
            let positiveMaxima = maxSpeeds.filter { $0 > 0 }
            let peerMax = positiveMaxima.max()
            for i in maxSpeeds.indices where maxSpeeds[i] <= 0 {
                maxSpeeds[i] = peerMax ?? FanRPMBounds.fallbackMaxWhenSMCUnreadable
            }
            
            // Update on main thread (assign only on change to limit publisher churn and downstream SMC writes).
            DispatchQueue.main.async {
                if self.cpuTemperature != cpuTemp { self.cpuTemperature = cpuTemp }
                if self.gpuTemperature != gpuTemp { self.gpuTemperature = gpuTemp }
                if self.fanSpeeds != speeds { self.fanSpeeds = speeds }
                if self.fanMinSpeeds != minSpeeds { self.fanMinSpeeds = minSpeeds }
                if self.fanMaxSpeeds != maxSpeeds { self.fanMaxSpeeds = maxSpeeds }
                if self.fanModes != modes { self.fanModes = modes }
                if self.fanTargets != targets { self.fanTargets = targets }

                if self.numberOfFans == 0 && !speeds.isEmpty {
                    self.numberOfFans = speeds.count
                }
                self.onReadingsUpdated?()
            }
        }
    }
    
    // MARK: - SMC Data Parsing
    
    // Type codes
    private let DATA_TYPE_FLT = fourCharCodeFrom("flt ")
    private let DATA_TYPE_SP78 = fourCharCodeFrom("sp78")
    private let DATA_TYPE_UINT8 = fourCharCodeFrom("ui8 ")
    private let DATA_TYPE_UINT16 = fourCharCodeFrom("ui16")
    private let DATA_TYPE_UINT32 = fourCharCodeFrom("ui32")
    private let DATA_TYPE_SINT16 = fourCharCodeFrom("si16")
    
    private func parseSMCBytes(_ bytes: SMCBytes, dataType: UInt32, dataSize: UInt32) -> Double? {
        switch dataType {
        case DATA_TYPE_FLT:
            if dataSize == 4 {
                let bits = UInt32(bytes.0)
                    | (UInt32(bytes.1) << 8)
                    | (UInt32(bytes.2) << 16)
                    | (UInt32(bytes.3) << 24)
                return Double(Float32(bitPattern: bits))
            }
            
        case DATA_TYPE_SP78:
            if dataSize == 2 {
                let val = (UInt16(bytes.0) << 8) | UInt16(bytes.1)
                return Double(Int16(bitPattern: val)) / 256.0
            }
            
        case DATA_TYPE_UINT8:
            if dataSize == 1 {
                return Double(bytes.0)
            }
            
        case DATA_TYPE_UINT16:
            if dataSize == 2 {
                return Double((Int(bytes.0) << 8) | Int(bytes.1))
            }
            
        case DATA_TYPE_UINT32:
            if dataSize == 4 {
                let val = (UInt32(bytes.0) << 24)
                    | (UInt32(bytes.1) << 16)
                    | (UInt32(bytes.2) << 8)
                    | UInt32(bytes.3)
                return Double(val)
            }
        
        case DATA_TYPE_SINT16:
            if dataSize == 2 {
                let val = (UInt16(bytes.0) << 8) | UInt16(bytes.1)
                return Double(Int16(bitPattern: val))
            }
            
        default:
            if dataSize == 2 {
                return Double((Int(bytes.0) << 8) | Int(bytes.1))
            }
        }
        
        return nil
    }
    
    // MARK: - SMC Read Operations
    
    // Generic read that handles types automatically
    func readSMCValue(key: String) -> Double? {
        readSMCValue(keyCode: fourCharCodeFrom(key))
    }

    private func resolveKeyInfo(keyCode: UInt32) -> SMCKeyData_keyInfo_t? {
        guard smcConnection != 0 else { return nil }
        if let cached = keyInfoCache[keyCode] {
            switch cached {
            case .found(let info): return info
            case .absent: return nil
            }
        }
        var input = SMCParamStruct()
        input.key = keyCode
        input.data8 = SMC_CMD_READ_KEYINFO

        var output = SMCParamStruct()
        let inputSize = MemoryLayout<SMCParamStruct>.size
        var outputSize = MemoryLayout<SMCParamStruct>.size

        let result = IOConnectCallStructMethod(
            smcConnection,
            KERNEL_INDEX_SMC,
            &input,
            inputSize,
            &output,
            &outputSize
        )

        if result != kIOReturnSuccess || output.result != 0 {
            if result == kIOReturnSuccess && output.result == SMC_RESULT_KEY_NOT_FOUND {
                keyInfoCache[keyCode] = .absent
            }
            return nil
        }

        let info = output.keyInfo
        if info.dataSize == 0 || info.dataSize > 32 {
            return nil
        }
        keyInfoCache[keyCode] = .found(info)
        return info
    }

    private func readSMCValue(keyCode: UInt32, keyInfo: SMCKeyData_keyInfo_t) -> Double? {
        guard smcConnection != 0 else { return nil }
        var input = SMCParamStruct()
        input.key = keyCode
        input.keyInfo = keyInfo
        input.data8 = SMC_CMD_READ_BYTES

        var output = SMCParamStruct()
        let inputSize = MemoryLayout<SMCParamStruct>.size
        var outputSize = MemoryLayout<SMCParamStruct>.size

        let result = IOConnectCallStructMethod(
            smcConnection,
            KERNEL_INDEX_SMC,
            &input,
            inputSize,
            &output,
            &outputSize
        )

        if result != kIOReturnSuccess || output.result != 0 {
            return nil
        }

        return parseSMCBytes(output.bytes, dataType: keyInfo.dataType, dataSize: keyInfo.dataSize)
    }

    private func readSMCValue(keyCode: UInt32) -> Double? {
        guard let keyInfo = resolveKeyInfo(keyCode: keyCode) else { return nil }
        return readSMCValue(keyCode: keyCode, keyInfo: keyInfo)
    }

    /// Hottest plausible sensor across a candidate list. After probing on the
    /// first poll, stores only present sensors in `activeCache` so subsequent
    /// polls iterate a dense array with zero dictionary lookups or absent skips.
    private func hottestTemperature(
        candidateKeyCodes: [UInt32],
        activeCache: inout [(keyCode: UInt32, keyInfo: SMCKeyData_keyInfo_t)]?,
        floor: Double = 10,
        ceiling: Double = 130
    ) -> Double? {
        if activeCache == nil {
            var present: [(keyCode: UInt32, keyInfo: SMCKeyData_keyInfo_t)] = []
            present.reserveCapacity(candidateKeyCodes.count)
            for keyCode in candidateKeyCodes {
                if let info = resolveKeyInfo(keyCode: keyCode) {
                    present.append((keyCode, info))
                }
            }
            // Only freeze the compact list once SMC answered for at least one key;
            // if SMC was temporarily unavailable, re-probe on the next poll.
            if !present.isEmpty {
                activeCache = present
            }
        }
        var hottest: Double? = nil
        if let sensors = activeCache {
            for sensor in sensors {
                if let t = readSMCValue(keyCode: sensor.keyCode, keyInfo: sensor.keyInfo), t > floor, t < ceiling {
                    hottest = max(hottest ?? t, t)
                }
            }
        } else {
            for keyCode in candidateKeyCodes {
                if let t = readSMCValue(keyCode: keyCode), t > floor, t < ceiling {
                    hottest = max(hottest ?? t, t)
                }
            }
        }
        return hottest
    }
    
    private func readFanMode(_ keys: FanKeyCodes) -> Int? {
        if let lowercase = usesLowercaseFanModeKey {
            return readSMCInteger(keyCode: lowercase ? keys.modeLower : keys.modeUpper)
        }
        if let mode = readSMCInteger(keyCode: keys.modeUpper) {
            usesLowercaseFanModeKey = false
            return mode
        }
        if let mode = readSMCInteger(keyCode: keys.modeLower) {
            usesLowercaseFanModeKey = true
            return mode
        }
        return nil
    }

    /// Reads a constant hardware fan limit (`F%dMn`, `F%dMx`) once and reuses
    /// it on subsequent polls, falling back to SMC reads only until a positive
    /// value is obtained.
    private func readFanLimitCached(keyCode: UInt32) -> Int? {
        if let cached = lastGoodFanValues[keyCode], cached > 0 {
            return cached
        }
        return readFanValueHoldingLast(keyCode: keyCode)
    }

    /// A fan speed (`F%dAc`) or limit, or the last good reading when this read fails.
    private func readFanValueHoldingLast(keyCode: UInt32) -> Int? {
        if let value = readSMCInteger(keyCode: keyCode) {
            lastGoodFanValues[keyCode] = value
            return value
        }
        return lastGoodFanValues[keyCode]
    }

    /// The SMC value as a whole number, or nil when it doesn't read or isn't
    /// a plausible fan value. Int() of a NaN or huge float would crash.
    private func readSMCInteger(keyCode: UInt32) -> Int? {
        guard let value = readSMCValue(keyCode: keyCode), value.isFinite, value >= 0, value < 100_000 else { return nil }
        return Int(value)
    }
}
