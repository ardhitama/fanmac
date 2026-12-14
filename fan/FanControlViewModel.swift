//
//  FanControlViewModel.swift
//  FanMac
//  Copyright (C) 2026 Ardhitama
//  SPDX-License-Identifier: GPL-3.0-or-later
//  Additional terms for the FanMac name and icon: see NOTICE.
//
//  The app's state for the popover, Settings and the menu bar: readings from
//  SystemMonitor, fan control through FanController, and the alerts.
//

import Foundation
import Combine
import SwiftUI
import AppKit
import UserNotifications

@MainActor
class FanControlViewModel: ObservableObject {
    // Temperature readings
    @Published var cpuTemperature: Double?
    @Published var gpuTemperature: Double?
    
    // Fan data
    @Published var fanSpeeds: [Int] = []
    @Published var fanMinSpeeds: [Int] = []
    @Published var fanMaxSpeeds: [Int] = []
    @Published var numberOfFans: Int = 0
    /// This Mac has no fans (see SystemMonitor.hasNoFans).
    @Published var hasNoFans = false
    @Published var currentFanSpeed: Int = 0
    
    // Control state
    @Published var controlMode: ControlMode = .manual
    @Published var manualSpeed: Int = 2000
    @Published var autoThreshold: Double = 60.0
    @Published var autoMaxSpeed: Int = 4500
    @Published var autoAggressiveness: Double = 1.5

    /// When true (manual mode), each fan uses its own target RPM from `manualSpeeds`.
    @Published var perFanManualControl: Bool = false
    @Published var manualSpeeds: [Int] = []
    
    // Status
    @Published var isMonitoring = false
    @Published var hasAccess = false
    @Published var lastError: String?
    /// True while FanMac holds the fans; false while macOS controls them.
    @Published var isControlEnabled = false
    /// Per-fan targets FanMac last applied; empty while macOS controls the fans.
    @Published var appliedTargets: [Int] = []
    @Published var lastFailure: FanControlFailure?
    @Published var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState

    // Settings
    @Published var statusBarDisplayMode: String = "temperature"
    @Published private(set) var enableNotifications = true
    @Published private(set) var highTempAlert: Double = 85.0
    @Published private(set) var autoSwitchMode = false
    /// Set once an alert fires; cleared when the CPU cools 5 °C below the threshold.
    private var highTempAlertShown = false
    
    private let systemMonitor: SystemMonitor
    let fanController: FanController
    private var cancellables = Set<AnyCancellable>()

    /// Notified on the main thread whenever `SystemMonitor` completes a sensor poll.
    var onReadingsUpdated: (() -> Void)? {
        get { systemMonitor.onReadingsUpdated }
        set { systemMonitor.onReadingsUpdated = newValue }
    }
    
    /// Tests pass their own monitor and helper. A default argument would
    /// build the monitor outside the main actor.
    init(systemMonitor: SystemMonitor? = nil, helperRunner: HelperRunner? = nil) {
        let systemMonitor = systemMonitor ?? SystemMonitor()
        self.systemMonitor = systemMonitor
        self.fanController = FanController(systemMonitor: systemMonitor, helperRunner: helperRunner)
        
        // Load settings from UserDefaults
        let defaults = UserDefaults.standard
        self.statusBarDisplayMode = defaults.string(forKey: "statusBarDisplayMode") ?? "temperature"
        self.enableNotifications = defaults.object(forKey: "enableNotifications") as? Bool ?? true
        let savedAlert = defaults.double(forKey: "highTempAlert")
        self.highTempAlert = (savedAlert.isFinite && savedAlert > 0) ? min(95, max(70, savedAlert)) : 85.0
        self.autoSwitchMode = defaults.object(forKey: "autoSwitchMode") as? Bool ?? false
        
        setupBindings()
        setupSettingsObservers()
        setupSleepWakeNotifications()
    }
    
    private func setupSettingsObservers() {
        // Alert once when the CPU crosses the threshold, and auto-switch when configured.
        $cpuTemperature
            .sink { [weak self] temp in
                guard let self, let cpuTemp = temp, cpuTemp.isFinite else { return }
                if cpuTemp > self.highTempAlert {
                    if self.enableNotifications && !self.highTempAlertShown {
                        self.highTempAlertShown = true
                        self.showHighTempNotification(cpuTemp)
                    }
                    if self.autoSwitchMode && self.fanController.mode != .automatic {
                        print("Auto-switching to automatic mode due to high temperature: \(cpuTemp)°C")
                        self.setControlMode(.automatic)
                    }
                } else if cpuTemp < self.highTempAlert - 5 {
                    self.highTempAlertShown = false
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .map { _ in ProcessInfo.processInfo.thermalState }
            .receive(on: DispatchQueue.main)
            .assign(to: &$thermalState)
    }

    // MARK: - Settings

    func setEnableNotifications(_ enabled: Bool) {
        enableNotifications = enabled
        UserDefaults.standard.set(enabled, forKey: "enableNotifications")
    }

    func setHighTempAlert(_ celsius: Double) {
        guard celsius.isFinite else { return }
        let clamped = min(95, max(70, celsius))
        highTempAlert = clamped
        UserDefaults.standard.set(clamped, forKey: "highTempAlert")
    }

    func setAutoSwitchMode(_ enabled: Bool) {
        autoSwitchMode = enabled
        UserDefaults.standard.set(enabled, forKey: "autoSwitchMode")
    }

    var monitoringInterval: TimeInterval {
        let saved = UserDefaults.standard.double(forKey: SystemMonitor.monitoringIntervalKey)
        return saved > 0 ? saved : SystemMonitor.defaultMonitoringInterval
    }

    func setMonitoringInterval(_ seconds: TimeInterval) {
        systemMonitor.setMonitoringInterval(seconds)
    }
    
    /// Posts the alert through Notification Center. The first alert asks
    /// for permission; once the person has answered, asking again returns
    /// their answer without a prompt. (NSUserNotification, used before, has
    /// been deprecated since macOS 11.)
    private func showHighTempNotification(_ temperature: Double) {
        // Notification Center serves only apps; the test runner isn't one.
        guard Bundle.main.bundleURL.pathExtension == "app", temperature.isFinite else { return }
        let content = UNMutableNotificationContent()
        content.title = "The CPU is hot"
        content.body = "It’s at \(Int(temperature.rounded())) °C, above your alert temperature of \(Int(highTempAlert)) °C."
            + (fanController.mode == .automatic || hasNoFans ? "" : " Auto speeds the fans up with the heat.")
        content.sound = .default
        let request = UNNotificationRequest(identifier: "highTemperature", content: content, trigger: nil)
        Task {
            let center = UNUserNotificationCenter.current()
            do {
                // Asks the first time only; afterwards it returns the person's choice.
                guard try await center.requestAuthorization(options: [.alert, .sound]) else { return }
                try await center.add(request)
            } catch {
                print("FanControl: can’t post the alert: \(error.localizedDescription)")
            }
        }
    }
    
    private func setupBindings() {
        let main = DispatchQueue.main
        // SystemMonitor always publishes on main; assign synchronously without
        // queuing redundant DispatchQueue.main.async hops per property.
        systemMonitor.$cpuTemperature.removeDuplicates().assign(to: &$cpuTemperature)
        systemMonitor.$gpuTemperature.removeDuplicates().assign(to: &$gpuTemperature)
        systemMonitor.$fanSpeeds.removeDuplicates().sink { [weak self] speeds in
            guard let self else { return }
            self.fanSpeeds = speeds
            self.recomputeCurrentFanSpeed(speeds: speeds, fanCount: self.numberOfFans)
        }.store(in: &cancellables)
        systemMonitor.$fanMinSpeeds.removeDuplicates().assign(to: &$fanMinSpeeds)
        systemMonitor.$fanMaxSpeeds.removeDuplicates().assign(to: &$fanMaxSpeeds)
        systemMonitor.$numberOfFans.removeDuplicates().sink { [weak self] count in
            guard let self else { return }
            self.numberOfFans = count
            self.recomputeCurrentFanSpeed(speeds: self.fanSpeeds, fanCount: count)
        }.store(in: &cancellables)
        systemMonitor.$hasNoFans.removeDuplicates().assign(to: &$hasNoFans)
        systemMonitor.$isMonitoring.removeDuplicates().assign(to: &$isMonitoring)
        systemMonitor.$hasAccess.removeDuplicates().assign(to: &$hasAccess)
        systemMonitor.$lastError.removeDuplicates().assign(to: &$lastError)

        // Fan controller bindings
        fanController.$mode.receive(on: main).assign(to: &$controlMode)
        fanController.$manualSpeed.receive(on: main).assign(to: &$manualSpeed)
        fanController.$perFanManualControl.receive(on: main).assign(to: &$perFanManualControl)
        fanController.$manualSpeeds.receive(on: main).assign(to: &$manualSpeeds)
        fanController.$autoThreshold.receive(on: main).assign(to: &$autoThreshold)
        fanController.$autoMaxSpeed.receive(on: main).assign(to: &$autoMaxSpeed)
        fanController.$autoAggressiveness.receive(on: main).assign(to: &$autoAggressiveness)
        fanController.$isControlEnabled.receive(on: main).assign(to: &$isControlEnabled)
        fanController.$appliedTargets.receive(on: main).assign(to: &$appliedTargets)
        fanController.$lastFailure.receive(on: main).assign(to: &$lastFailure)
    }

    /// Average reported RPM across detected fans (display / menu bar).
    private func recomputeCurrentFanSpeed(speeds: [Int], fanCount: Int) {
        let next: Int
        if speeds.isEmpty || fanCount <= 0 {
            next = 0
        } else {
            let slice = min(speeds.count, fanCount)
            let sum = speeds.prefix(slice).reduce(0, +)
            next = Int(round(Double(sum) / Double(slice)))
        }
        if currentFanSpeed != next {
            currentFanSpeed = next
        }
    }
    
    // MARK: - Monitoring Control
    
    private func setupSleepWakeNotifications() {
        // Combine subscriptions auto-unsubscribe on deinit, avoiding leaked observers.
        // A display sleep or screen lock leaves the fans alone: only the Mac's own
        // sleep hands them back.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in
                print("FanControl: System going to sleep - restoring system control")
                self?.fanController.handBackForSleep()
            }
            .store(in: &cancellables)

        let wakeNotifications: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in wakeNotifications {
            workspace.publisher(for: name)
                .sink { [weak self] _ in
                    print("FanControl: System woke up - reapplying user settings")
                    self?.fanController.reapplyAfterWake()
                }
                .store(in: &cancellables)
        }

        DistributedNotificationCenter.default()
            .publisher(for: NSNotification.Name("com.apple.screenIsUnlocked"))
            .sink { [weak self] _ in
                print("FanControl: System woke up - reapplying user settings")
                self?.fanController.reapplyAfterWake()
            }
            .store(in: &cancellables)
    }
    
    // MARK: - Monitoring Control
    
    func startMonitoring() {
        systemMonitor.startMonitoring()
    }
    
    func stopMonitoring() {
        systemMonitor.stopMonitoring()
    }
    
    // MARK: - Fan Control
    
    func setManualSpeed(_ speed: Int) {
        fanController.setManualSpeed(speed)
    }

    func setPerFanManualControl(_ enabled: Bool) {
        fanController.setPerFanManualControl(enabled)
    }

    func setManualSpeedForFan(index: Int, speed: Int) {
        fanController.setManualSpeed(fanIndex: index, speed: speed)
    }

    /// Lower bound for unified sliders when SMC minima are known.
    var effectiveUnifiedMinRPM: Int {
        fanMinSpeeds.min() ?? FanRPMBounds.fallbackMinWhenSMCUnreadable
    }

    /// Upper bound for unified sliders when SMC maxima are known.
    var effectiveUnifiedMaxRPM: Int {
        fanMaxSpeeds.max() ?? FanRPMBounds.fallbackMaxWhenSMCUnreadable
    }

    func minRPM(atFan index: Int) -> Int {
        guard index >= 0, index < fanMinSpeeds.count else { return FanRPMBounds.fallbackMinWhenSMCUnreadable }
        return fanMinSpeeds[index]
    }

    func maxRPM(atFan index: Int) -> Int {
        guard index >= 0, index < fanMaxSpeeds.count else { return FanRPMBounds.fallbackMaxWhenSMCUnreadable }
        return fanMaxSpeeds[index]
    }

    /// Mean fan utilization in \([0,100]\) using each fan's SMC min/max span.
    var averageFanLoadPercent: Int {
        FanRPMBounds.averageLoadPercent(
            speeds: fanSpeeds,
            minSpeeds: fanMinSpeeds,
            maxSpeeds: fanMaxSpeeds,
            fallbackCurrentSpeed: currentFanSpeed
        )
    }
    
    func setControlMode(_ mode: ControlMode) {
        fanController.setMode(mode)
    }
    
    /// Hands the fans back to macOS before FanMac quits; see `FanController.handBackForQuit`.
    func handBackFansForQuit(completion: @escaping () -> Void) {
        fanController.handBackForQuit(completion: completion)
    }

    /// Repeats whatever last failed: handing the fans back, or the current mode's targets.
    func retryFanControl() {
        if lastFailure?.operation == .restoreSystemControl {
            fanController.restoreAutomaticControl()
        } else {
            fanController.reapplySettings()
        }
    }
    
    func setAutoThreshold(_ threshold: Double) {
        fanController.setAutoThreshold(threshold)
    }
    
    func setAutoMaxSpeed(_ speed: Int) {
        fanController.setAutoMaxSpeed(speed)
    }
    
    func setAutoAggressiveness(_ value: Double) {
        fanController.setAutoAggressiveness(value)
    }
    
    // MARK: - Helper Functions
    
    func getMaxTemperature() -> Double {
        return max(cpuTemperature ?? 0, gpuTemperature ?? 0)
    }
}
