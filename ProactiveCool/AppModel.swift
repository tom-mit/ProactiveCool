//
//  AppModel.swift
//  ProactiveCool
//
//  Observable app state, background SMC polling, and daemon socket control
//

import AppKit
import Foundation
import Observation

nonisolated struct SensorMetadata: Sendable {
    let fanLimits: [(min: Float, max: Float)]
    let sensorCount: Int
}

nonisolated struct SensorSnapshot: Sendable {
    let peakTemp: Float?
    let peakKey: String?
    let ambientTemp: Float?
    let fanRPMs: [Int]
    let isDaemonAvailable: Bool
}

/// Owns `FanController` off the main actor so all IOKit SMC reads run
/// serialized on a background executor without blocking the UI.
private actor SensorReader {
    private let controller: FanController

    init() throws {
        self.controller = try FanController()
    }

    func metadata() -> SensorMetadata {
        SensorMetadata(
            fanLimits: controller.fanLimits,
            sensorCount: controller.dieTempKeys.count
        )
    }

    func snapshot() -> SensorSnapshot {
        let peak = controller.readPeakTemp()
        let ambient = controller.readAmbientTemp()
        let rpms = controller.readFanRPMs()
        let daemonAvailable = FileManager.default.fileExists(atPath: DaemonSocket.path)
        return SensorSnapshot(
            peakTemp: peak?.temp,
            peakKey: peak?.key,
            ambientTemp: ambient,
            fanRPMs: rpms,
            isDaemonAvailable: daemonAvailable
        )
    }
}

/// Renders the two-line stacked menu bar indicator (`core | ambient` on top,
/// RPM on bottom) as a transparent template `NSImage` so macOS automatically
/// tints it white/black to match the menu bar appearance.
enum MenuBarLabelRenderer {
    private static let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        return style
    }()

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)

    private static let primaryAttributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.black,
        .paragraphStyle: paragraph,
    ]

    private static let separatorAttributes: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.black.withAlphaComponent(0.55),
        .paragraphStyle: paragraph,
    ]

    private static let separator = NSAttributedString(string: " | ", attributes: separatorAttributes)

    static func render(core: String, ambient: String, rpm: String) -> NSImage {
        let topLine = NSMutableAttributedString(string: core, attributes: primaryAttributes)
        topLine.append(separator)
        topLine.append(NSAttributedString(string: ambient, attributes: primaryAttributes))

        let bottomLine = NSAttributedString(string: rpm, attributes: primaryAttributes)

        // Keep width stable (44 pt covers up to "100 | 99") and grow only if needed
        let contentWidth = max(topLine.size().width, bottomLine.size().width)
        let width = max(44, ceil(contentWidth) + 4)
        let size = NSSize(width: width, height: 22)

        let image = NSImage(size: size, flipped: true) { rect in
            let topRect = NSRect(x: 0, y: 1, width: rect.width, height: 11)
            let bottomRect = NSRect(x: 0, y: 11, width: rect.width, height: 11)

            topLine.draw(in: topRect)
            bottomLine.draw(in: bottomRect)
            return true
        }
        image.isTemplate = true
        return image
    }
}

@MainActor
@Observable
final class AppModel {
    private struct ControlState: Equatable {
        var isEnabled: Bool
        var isTargetTempMode: Bool
        var targetTempC: Int

        var daemonCommand: DaemonCommand {
            guard isEnabled else { return .auto }
            return isTargetTempMode ? .target(targetTempC) : .max
        }
    }

    private static let pollInterval: Duration = .seconds(3)
    private static let pollTolerance: Duration = .milliseconds(500)
    private static let heartbeatInterval: Duration = .seconds(5)
    private static let heartbeatTolerance: Duration = .milliseconds(500)
    private static let targetDebounceInterval: Duration = .milliseconds(200)

    private static let targetTempModeDefaultsKey = "ProactiveCool.isTargetTempMode"
    private static let targetTempCDefaultsKey = "ProactiveCool.targetTempC"

    private(set) var peakTemp: Float?
    private(set) var peakKey: String?
    private(set) var ambientTemp: Float?
    private(set) var fanRPMs: [Int] = []
    private(set) var fanLimits: [(min: Float, max: Float)] = []
    private(set) var sensorCount: Int = 0
    private(set) var errorMessage: String?
    private(set) var menuBarImage: NSImage
    private(set) var accessibilitySummary: String

    private(set) var isProactiveCoolEnabled = false
    private(set) var isTargetTempMode: Bool
    private(set) var targetTempC: Int
    private(set) var isDaemonAvailable = false
    /// True only while an explicit power or mode toggle is syncing to the daemon.
    /// Live target-temperature slider updates serialize in the background without disabling toggles.
    private(set) var isUpdatingControlMode = false
    private(set) var daemonErrorMessage: String?

    private var lastCoreText = "--"
    private var lastAmbientText = "--"
    private var lastRPMText = "--"
    private var pollingTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var targetDebounceTask: Task<Void, Never>?
    private var commandSyncTask: Task<Void, Never>?
    private var confirmedControlState: ControlState

    private var desiredControlState: ControlState {
        ControlState(
            isEnabled: isProactiveCoolEnabled,
            isTargetTempMode: isTargetTempMode,
            targetTempC: targetTempC
        )
    }

    init() {
        let defaults = UserDefaults.standard
        let savedMode = defaults.bool(forKey: Self.targetTempModeDefaultsKey)
        let savedTemp: Int
        if defaults.object(forKey: Self.targetTempCDefaultsKey) != nil {
            savedTemp = TargetTempLimits.clamp(defaults.integer(forKey: Self.targetTempCDefaultsKey))
        } else {
            savedTemp = TargetTempLimits.defaultTempC
        }

        self.isTargetTempMode = savedMode
        self.targetTempC = savedTemp
        self.confirmedControlState = ControlState(
            isEnabled: false,
            isTargetTempMode: savedMode,
            targetTempC: savedTemp
        )
        self.menuBarImage = MenuBarLabelRenderer.render(core: "--", ambient: "--", rpm: "--")
        self.accessibilitySummary = "Loading Sensors"
        self.isDaemonAvailable = FileManager.default.fileExists(atPath: DaemonSocket.path)
        startPolling()
    }

    func setProactiveCoolEnabled(_ enabled: Bool) {
        guard !isUpdatingControlMode, enabled != isProactiveCoolEnabled else { return }

        cancelPendingTargetDebounce()

        isProactiveCoolEnabled = enabled
        isUpdatingControlMode = true
        if daemonErrorMessage != nil { daemonErrorMessage = nil }

        if !enabled {
            stopHeartbeat()
        }

        startCommandSync()
    }

    func setTargetTempMode(_ useTargetTemp: Bool) {
        guard useTargetTemp != isTargetTempMode else { return }

        if !isProactiveCoolEnabled {
            isTargetTempMode = useTargetTemp
            UserDefaults.standard.set(useTargetTemp, forKey: Self.targetTempModeDefaultsKey)
            return
        }

        guard !isUpdatingControlMode else { return }

        cancelPendingTargetDebounce()

        isTargetTempMode = useTargetTemp
        UserDefaults.standard.set(useTargetTemp, forKey: Self.targetTempModeDefaultsKey)
        isUpdatingControlMode = true
        if daemonErrorMessage != nil { daemonErrorMessage = nil }

        startCommandSync()
    }

    func setTargetTemp(_ newTempC: Int) {
        let clamped = TargetTempLimits.clamp(newTempC)
        guard clamped != targetTempC else { return }

        targetTempC = clamped
        UserDefaults.standard.set(clamped, forKey: Self.targetTempCDefaultsKey)

        guard isProactiveCoolEnabled && isTargetTempMode else { return }
        scheduleTargetTempSync()
    }

    private func cancelPendingTargetDebounce() {
        targetDebounceTask?.cancel()
        targetDebounceTask = nil
    }

    private func scheduleTargetTempSync() {
        cancelPendingTargetDebounce()
        targetDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.targetDebounceInterval)
            guard let self, !Task.isCancelled else { return }
            self.targetDebounceTask = nil
            self.startCommandSync()
        }
    }

    /// Returns the next desired control state that needs to be reconciled with the daemon,
    /// or `nil` when the daemon already matches the user's settled UI state.
    private func pendingSyncTarget() -> ControlState? {
        let desired = desiredControlState
        if desired.isEnabled != confirmedControlState.isEnabled {
            return desired
        }
        guard desired.isEnabled else {
            return nil
        }
        if desired.isTargetTempMode != confirmedControlState.isTargetTempMode {
            return desired
        }
        if desired.isTargetTempMode,
           desired.targetTempC != confirmedControlState.targetTempC,
           targetDebounceTask == nil {
            return desired
        }
        return nil
    }

    /// Serializes all daemon control commands so target-temperature updates can run without
    /// disabling toggles while still guaranteeing ordered execution with power/mode changes.
    private func startCommandSync() {
        guard commandSyncTask == nil else { return }
        guard pendingSyncTarget() != nil else {
            if isUpdatingControlMode { isUpdatingControlMode = false }
            return
        }

        commandSyncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.commandSyncTask = nil
                if self.isUpdatingControlMode {
                    self.isUpdatingControlMode = false
                }
            }

            while let target = self.pendingSyncTarget() {
                if self.daemonErrorMessage != nil {
                    self.daemonErrorMessage = nil
                }

                let command = target.daemonCommand
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try DaemonClient.send(command)
                    }.value

                    let wasEnabled = self.confirmedControlState.isEnabled
                    self.confirmedControlState = target
                    if !self.isDaemonAvailable {
                        self.isDaemonAvailable = true
                    }
                    if target.isEnabled && self.isProactiveCoolEnabled && (!wasEnabled || self.heartbeatTask == nil) {
                        self.startHeartbeat()
                    }
                } catch {
                    // If the user triggered a newer control change while this command was in flight,
                    // continue the loop to apply their latest intent instead of rolling it back.
                    if self.desiredControlState.daemonCommand != command {
                        continue
                    }

                    self.rollbackFailedControlChange(attempted: target)
                    self.daemonErrorMessage = "\(error)"
                    let daemonExists = FileManager.default.fileExists(atPath: DaemonSocket.path)
                    if self.isDaemonAvailable != daemonExists {
                        self.isDaemonAvailable = daemonExists
                    }
                    break
                }
            }
        }
    }

    private func rollbackFailedControlChange(attempted target: ControlState) {
        if target.isEnabled != confirmedControlState.isEnabled {
            isProactiveCoolEnabled = confirmedControlState.isEnabled
            if confirmedControlState.isEnabled && heartbeatTask == nil {
                startHeartbeat()
            }
        } else if target.isTargetTempMode != confirmedControlState.isTargetTempMode {
            isTargetTempMode = confirmedControlState.isTargetTempMode
            UserDefaults.standard.set(confirmedControlState.isTargetTempMode, forKey: Self.targetTempModeDefaultsKey)
        }
    }

    // MARK: - Heartbeat Watchdog

    private func startHeartbeat() {
        stopHeartbeat()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeatInterval, tolerance: Self.heartbeatTolerance)
                guard let self, !Task.isCancelled, self.isProactiveCoolEnabled else { break }

                do {
                    try await Task.detached(priority: .utility) {
                        try DaemonClient.send(.ping, timeoutSeconds: 2)
                    }.value
                } catch DaemonClientError.daemonRejected("inactive") {
                    guard !Task.isCancelled else { break }
                    // Daemon already returned to macOS automatic control (e.g. after restart or timeout)
                    self.cancelPendingTargetDebounce()
                    self.isProactiveCoolEnabled = false
                    self.confirmedControlState.isEnabled = false
                    break
                } catch DaemonClientError.daemonUnavailable {
                    guard !Task.isCancelled else { break }
                    self.cancelPendingTargetDebounce()
                    self.isProactiveCoolEnabled = false
                    self.confirmedControlState.isEnabled = false
                    self.isDaemonAvailable = false
                    break
                } catch {
                    // Transient I/O error: retry on next interval before watchdog expires
                    continue
                }
            }

            if let self, !Task.isCancelled {
                self.heartbeatTask = nil
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    // MARK: - Sensor Polling

    private func startPolling() {
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            let reader: SensorReader
            do {
                reader = try await Task.detached(priority: .utility) {
                    try SensorReader()
                }.value
            } catch {
                self?.errorMessage = "\(error)"
                return
            }

            let meta = await reader.metadata()
            if let self, !Task.isCancelled {
                self.fanLimits = meta.fanLimits
                self.sensorCount = meta.sensorCount
            }

            while !Task.isCancelled {
                let snapshot = await reader.snapshot()
                guard let self, !Task.isCancelled else { break }
                self.apply(snapshot)
                try? await Task.sleep(for: Self.pollInterval, tolerance: Self.pollTolerance)
            }
        }
    }

    private func apply(_ snapshot: SensorSnapshot) {
        if errorMessage != nil { errorMessage = nil }
        if peakTemp != snapshot.peakTemp { peakTemp = snapshot.peakTemp }
        if peakKey != snapshot.peakKey { peakKey = snapshot.peakKey }
        if ambientTemp != snapshot.ambientTemp { ambientTemp = snapshot.ambientTemp }
        if fanRPMs != snapshot.fanRPMs { fanRPMs = snapshot.fanRPMs }
        if isDaemonAvailable != snapshot.isDaemonAvailable {
            isDaemonAvailable = snapshot.isDaemonAvailable
        }

        if snapshot.isDaemonAvailable,
           daemonErrorMessage == DaemonClientError.daemonUnavailable.description {
            daemonErrorMessage = nil
        }

        let coreText = snapshot.peakTemp.map { "\(Int($0.rounded()))" } ?? "--"
        let ambientText = snapshot.ambientTemp.map { "\(Int($0.rounded()))" } ?? "--"
        let maxRPM = snapshot.fanRPMs.max() ?? 0
        let rpmText = "\(maxRPM)"

        // Only update MenuBarExtra's observed properties when displayed text changes
        if coreText != lastCoreText || ambientText != lastAmbientText || rpmText != lastRPMText {
            lastCoreText = coreText
            lastAmbientText = ambientText
            lastRPMText = rpmText
            menuBarImage = MenuBarLabelRenderer.render(
                core: coreText,
                ambient: ambientText,
                rpm: rpmText
            )
            let corePart = snapshot.peakTemp.map { "Core \(Int($0.rounded())) C" } ?? "Temperature unknown"
            let ambientPart = snapshot.ambientTemp.map { ", Ambient \(Int($0.rounded())) C" } ?? ""
            accessibilitySummary = "\(corePart)\(ambientPart), Fan \(maxRPM) RPM"
        }
    }
}
