//
//  TargetTempRegulator.swift
//  ProactiveCoolDaemon
//
//  Filtered asymmetric PI regulator for sustained target-temperature fan control
//

import Foundation

/// Central tuning configuration for target-temperature fan regulation.
struct TargetTempConfig: Sendable {
    /// Minimum active fan speed floor whenever ProactiveCool controls the fans (RPM)
    static let minActiveRPM: Float = 3000

    /// Temperature sampling & PI update interval in milliseconds (1 Hz keeps SMC overhead low)
    let thermalIntervalMs: Int
    /// RPM slew-rate stepping interval in milliseconds (matches `FanRampConfig.intervalMs`)
    let rpmStepIntervalMs: Int
    /// Maximum upward acceleration (RPM/s) – matches Full Power ramp (300 RPM/s)
    let rampUpRPMPerSecond: Float
    /// Maximum downward deceleration (RPM/s) for acoustically smooth decay
    let rampDownRPMPerSecond: Float
    /// Exponential moving average smoothing factor for hotspot temperature (at 1 s tick)
    let emaAlpha: Float
    /// Offset subtracted from user target to form the internal setpoint (°C).
    /// Combined with `deadbandHalfWidthC = 1.0`, the deadband spans `[target - 2, target]`,
    /// treating the user's target temperature as the hard upper boundary with no upward threshold.
    let setpointOffsetC: Float
    /// Symmetric deadband half-width around the internal setpoint (°C)
    let deadbandHalfWidthC: Float
    /// Proportional gain when temperature exceeds target (normalized output per °C)
    let kpUp: Float
    /// Integral gain when temperature exceeds target (normalized output per °C·s)
    let kiUp: Float
    /// Proportional gain when temperature falls below `target - 2 °C` (normalized output per °C)
    let kpDown: Float
    /// Integral gain when temperature falls below `target - 2 °C` (normalized output per °C·s)
    let kiDown: Float
    /// Filtered temperature (°C) at or above which emergency acceleration engages
    let emergencyTempC: Float
    /// Continuous duration (s) filtered temperature must stay below `emergencyTempC` to exit emergency mode
    let emergencyClearSeconds: Float
    /// Consecutive failed SMC temperature reads before failing safe to macOS auto mode
    let maxConsecutiveReadFailures: Int
    /// Filtered temperature (°C) strictly below which fans enter standby (off via macOS auto)
    let fanOffTempC: Float
    /// Filtered temperature (°C) at or above which fans exit standby and resume at `minActiveRPM`
    let fanOnTempC: Float

    static let `default` = TargetTempConfig(
        thermalIntervalMs: 1000,
        rpmStepIntervalMs: FanRampConfig.intervalMs,
        rampUpRPMPerSecond: FanRampConfig.stepRPM * (1000.0 / Float(FanRampConfig.intervalMs)),
        rampDownRPMPerSecond: 75,
        emaAlpha: 0.30,
        setpointOffsetC: 1.0,
        deadbandHalfWidthC: 1.0,
        kpUp: 0.05,
        kiUp: 0.015,
        kpDown: 0.015,
        kiDown: 0.004,
        emergencyTempC: 87.0,
        emergencyClearSeconds: 1.0,
        maxConsecutiveReadFailures: 5,
        fanOffTempC: 50.0,
        fanOnTempC: 53.0
    )

    /// Number of RPM step ticks per thermal sample tick (e.g. 1000 ms / 250 ms = 4)
    var rpmStepsPerThermalSample: Int {
        max(1, thermalIntervalMs / max(1, rpmStepIntervalMs))
    }
}

/// Snapshot of regulator state returned after each thermal sample for logging/diagnostics.
struct ThermalRegulatorSnapshot: Sendable {
    let rawTempC: Float
    let filteredTempC: Float
    let targetTempC: Int
    let integral: Float
    let desiredNormalizedOutput: Float
    let isEmergencyActive: Bool
    let isStandby: Bool
}

/// Pure, IOKit-free asymmetric PI fan regulator with EMA smoothing, `[target - 2, target]` deadband,
/// overshoot bias, asymmetric slew-rate limiting (+300 / -75 RPM/s), filtered-temp emergency ramp,
/// and low-temperature standby hysteresis (`< 50 °C` off, `>= 53 °C` resume).
struct TargetTempRegulator: Sendable {
    struct FanRange: Sendable, Equatable {
        let floor: Float
        let max: Float

        var span: Float { Swift.max(0, max - floor) }

        func rpm(forNormalized u: Float) -> Float {
            let clamped = Swift.min(Swift.max(u, 0), 1)
            return floor + clamped * span
        }

        func normalized(forRPM rpm: Float) -> Float {
            guard span > 0 else { return 1 }
            return Swift.min(Swift.max((rpm - floor) / span, 0), 1)
        }
    }

    let config: TargetTempConfig
    let fanRanges: [FanRange]

    private(set) var targetTempC: Int
    private(set) var filteredTempC: Float?
    private(set) var integral: Float
    private(set) var currentRPMs: [Float]
    private(set) var desiredRPMs: [Float]
    private(set) var isEmergencyActive: Bool = false
    /// True while filtered temperature is in the low-temp standby zone (fans handed back to macOS auto)
    private(set) var isStandby: Bool = false

    /// Seconds elapsed since the first consecutive thermal reading strictly below `emergencyTempC`.
    /// `nil` while above `emergencyTempC` or when emergency mode is inactive.
    private var belowEmergencySeconds: Float?

    /// Internal PI setpoint (`targetTempC - 1 °C`), centered in `[target - 2, target]`.
    var setpointC: Float { Float(targetTempC) - config.setpointOffsetC }
    var upperDeadbandC: Float { setpointC + config.deadbandHalfWidthC }
    var lowerDeadbandC: Float { setpointC - config.deadbandHalfWidthC }

    /// Initialize bumplessly from the fans' current RPMs and hardware limits.
    /// Every fan starts at least at `max(TargetTempConfig.minActiveRPM, limits.min)` (clamped to `limits.max`).
    init(
        targetTempC: Int,
        fanLimits: [(min: Float, max: Float)],
        initialRPMs: [Float],
        config: TargetTempConfig = .default
    ) {
        self.config = config
        self.targetTempC = TargetTempLimits.clamp(targetTempC)

        let ranges = fanLimits.map { limit in
            let floor = min(max(TargetTempConfig.minActiveRPM, limit.min), limit.max)
            return FanRange(floor: floor, max: limit.max)
        }
        self.fanRanges = ranges

        var startingRPMs: [Float] = []
        startingRPMs.reserveCapacity(ranges.count)
        var normalizedSum: Float = 0

        for (index, range) in ranges.enumerated() {
            let actual = index < initialRPMs.count ? initialRPMs[index] : 0
            let start = min(max(actual, range.floor), range.max)
            startingRPMs.append(start)
            normalizedSum += range.normalized(forRPM: start)
        }

        self.currentRPMs = startingRPMs
        self.desiredRPMs = startingRPMs
        self.integral = ranges.isEmpty ? 0 : (normalizedSum / Float(ranges.count))
    }

    /// Update the user target temperature live without resetting EMA or integral state,
    /// immediately refreshing `desiredRPMs` from the latest filtered temperature without
    /// advancing the EMA or integral time step.
    mutating func setTargetTemp(_ newTargetTempC: Int) {
        targetTempC = TargetTempLimits.clamp(newTargetTempC)
        guard !isStandby, let filtered = filteredTempC else { return }

        let desiredU = desiredNormalizedOutput(forFilteredTemp: filtered)
        desiredRPMs = fanRanges.map { $0.rpm(forNormalized: desiredU) }
    }

    /// Process a new hotspot temperature reading (`dt` in seconds) and update `desiredRPMs`.
    mutating func updateThermal(rawTempC: Float, dt: Float) -> ThermalRegulatorSnapshot {
        let filtered: Float
        if let previous = filteredTempC {
            filtered = config.emaAlpha * rawTempC + (1 - config.emaAlpha) * previous
        } else {
            filtered = rawTempC
        }
        filteredTempC = filtered

        // Low-temperature standby hysteresis:
        // Turn fans off below `fanOffTempC` (< 50 °C) and resume at `minActiveRPM` once >= `fanOnTempC` (53 °C).
        if isStandby {
            guard filtered >= config.fanOnTempC else {
                return standbySnapshot(rawTempC: rawTempC, filteredTempC: filtered)
            }
            // Exit standby: resume cleanly from the active floor (3000 RPM)
            isStandby = false
            integral = 0
            currentRPMs = fanRanges.map(\.floor)
        } else if filtered < config.fanOffTempC {
            isStandby = true
            isEmergencyActive = false
            belowEmergencySeconds = nil
            integral = 0
            currentRPMs = Array(repeating: 0, count: fanRanges.count)
            desiredRPMs = Array(repeating: 0, count: fanRanges.count)
            return standbySnapshot(rawTempC: rawTempC, filteredTempC: filtered)
        }

        // Emergency latch on filtered temperature (>= 87 °C):
        // Accelerates at +300 RPM/s until max RPM is reached or filtered temp stays < 87 °C for 1 s.
        if filtered >= config.emergencyTempC {
            isEmergencyActive = true
            belowEmergencySeconds = nil
        } else if isEmergencyActive {
            if let elapsed = belowEmergencySeconds {
                let updated = elapsed + dt
                if updated >= config.emergencyClearSeconds {
                    isEmergencyActive = false
                    belowEmergencySeconds = nil
                } else {
                    belowEmergencySeconds = updated
                }
            } else {
                // First sample strictly below emergency threshold; start 1 s confirmation window
                belowEmergencySeconds = 0
            }
        }

        if isEmergencyActive {
            // Keep integral synced to current fan speed so handoff back to PI is bumpless
            integral = averageCurrentNormalizedOutput()
        } else if filtered > upperDeadbandC {
            // Above user's target temperature (no upward threshold): aggressive upward PI for overshoot bias
            let error = filtered - setpointC // > +1.0 °C
            let excessUp = filtered - upperDeadbandC // continuous from 0
            let proportional = config.kpUp * excessUp

            if integral + proportional < 1.0 {
                integral = min(1.0, integral + config.kiUp * error * dt)
            }
        } else if filtered < lowerDeadbandC {
            // Below `target - 2 °C`: gentle downward PI for slow, quiet decay
            let error = filtered - setpointC // < -1.0 °C
            let excessDown = filtered - lowerDeadbandC // continuous from 0
            let proportional = config.kpDown * excessDown

            if integral + proportional > 0.0 {
                integral = max(0.0, integral + config.kiDown * error * dt)
            }
        }

        let desiredU = desiredNormalizedOutput(forFilteredTemp: filtered)
        desiredRPMs = fanRanges.map { $0.rpm(forNormalized: desiredU) }

        return ThermalRegulatorSnapshot(
            rawTempC: rawTempC,
            filteredTempC: filtered,
            targetTempC: targetTempC,
            integral: integral,
            desiredNormalizedOutput: desiredU,
            isEmergencyActive: isEmergencyActive,
            isStandby: false
        )
    }

    private func standbySnapshot(rawTempC: Float, filteredTempC: Float) -> ThermalRegulatorSnapshot {
        ThermalRegulatorSnapshot(
            rawTempC: rawTempC,
            filteredTempC: filteredTempC,
            targetTempC: targetTempC,
            integral: 0,
            desiredNormalizedOutput: 0,
            isEmergencyActive: false,
            isStandby: true
        )
    }

    private func desiredNormalizedOutput(forFilteredTemp filtered: Float) -> Float {
        if isEmergencyActive {
            return 1.0
        } else if filtered > upperDeadbandC {
            let proportional = config.kpUp * (filtered - upperDeadbandC)
            return min(max(integral + proportional, 0.0), 1.0)
        } else if filtered < lowerDeadbandC {
            let proportional = config.kpDown * (filtered - lowerDeadbandC)
            return min(max(integral + proportional, 0.0), 1.0)
        } else {
            // Inside deadband `[target - 2, target]`: freeze integral and hold steady
            return integral
        }
    }

    /// Advance `currentRPMs` one slew-rate-limited step toward `desiredRPMs` (`dt` in seconds).
    /// Returns the new RPM targets if any fan changed, or `nil` when already at `desiredRPMs` or in standby.
    mutating func stepRPMs(dt: Float) -> [Float]? {
        guard !isStandby else { return nil }

        let maxUpStep = config.rampUpRPMPerSecond * dt
        let maxDownStep = config.rampDownRPMPerSecond * dt

        var changed = false
        for i in 0..<min(currentRPMs.count, desiredRPMs.count) {
            let range = fanRanges[i]
            let current = currentRPMs[i]
            let desired = min(max(desiredRPMs[i], range.floor), range.max)
            let delta = desired - current

            guard abs(delta) >= 0.01 else { continue }

            let next: Float
            if delta > 0 {
                next = min(current + maxUpStep, desired)
            } else {
                next = max(current - maxDownStep, desired)
            }
            let clamped = min(max(next, range.floor), range.max)
            if clamped != current {
                currentRPMs[i] = clamped
                changed = true
            }
        }

        return changed ? currentRPMs : nil
    }

    private func averageCurrentNormalizedOutput() -> Float {
        guard !fanRanges.isEmpty else { return 0 }
        var sum: Float = 0
        for i in 0..<min(fanRanges.count, currentRPMs.count) {
            sum += fanRanges[i].normalized(forRPM: currentRPMs[i])
        }
        return sum / Float(fanRanges.count)
    }
}
