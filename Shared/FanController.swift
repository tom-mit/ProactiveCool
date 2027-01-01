//
//  FanController.swift
//  ProactiveCool
//
//  To read from and write to the fan controller
//

import Foundation

nonisolated enum FanControllerError: Error, CustomStringConvertible {
    case smcConnectionFailed
    case readFailed(String)
    case writeFailed(String)

    var description: String {
        switch self {
        case .smcConnectionFailed:
            return "Connection to AppleSMC failed."
        case .readFailed(let key):
            return "Unable to read SMC-Key: \(key)"
        case .writeFailed(let key):
            return "Unable to write SMC-Key: \(key) (may require sudo)"
        }
    }
}

nonisolated final class FanController {
    private let smc: SMCConnection
    let fanCount: Int
    let fanLimits: [(min: Float, max: Float)]
    let dieTempKeys: [String]

    private let dieTempEntries: [(key: String, code: UInt32)]
    private let fanActualCodes: [UInt32]
    private let ambientKeyCode = SMCConnection.fourCharCode(SMCTempKey.ambient)

    init() throws {
        guard let connection = SMCConnection() else {
            throw FanControllerError.smcConnectionFailed
        }
        self.smc = connection

        // 1. Read Fan RPM (FNum)
        guard let countByte = connection.readKey(SMCFanKey.count)?.first else {
            throw FanControllerError.readFailed(SMCFanKey.count)
        }
        let count = Int(countByte)
        self.fanCount = count

        // 2. Cache the Min/Max-RPM and Actual-Key-Codes per Fan
        self.fanLimits = (0..<count).map { i in
            let minRPM = connection.readFloat(SMCFanKey.minimum(i)) ?? 0
            let maxRPM = connection.readFloat(SMCFanKey.maximum(i)) ?? 0
            return (min: minRPM, max: maxRPM)
        }
        self.fanActualCodes = (0..<count).map { i in
            SMCConnection.fourCharCode(SMCFanKey.actual(i))
        }

        // 3. Collect all active CPU/GPU-Die-Sensors (flt, 4B)
        var entries: [(key: String, code: UInt32)] = []
        let totalKeys = connection.getKeyCount()
        for idx: UInt32 in 0..<totalKeys {
            guard let key = connection.getKeyAtIndex(idx),
                  key.hasPrefix("TC") || key.hasPrefix("Tp") || key.hasPrefix("Tg") else {
                continue
            }
            guard let info = connection.getKeyInfo(key),
                  info.size == 4, info.type == "flt " else {
                continue
            }
            let code = SMCConnection.fourCharCode(key)
            if let temp = connection.readFloat(code: code), temp > 0, temp < 150 { // sanity check the temp values
                entries.append((key: key, code: code))
            }
        }
        self.dieTempEntries = entries
        self.dieTempKeys = entries.map(\.key)
    }

    // MARK: - Reading (no root required)

    /// Hottest CPU/GPU Core in the Package
    func readPeakTemp() -> (temp: Float, key: String)? {
        var peak: (temp: Float, key: String)?
        for entry in dieTempEntries {
            guard let temp = smc.readFloat(code: entry.code), temp > 0, temp < 150 else { // sanity check the temp values
                continue
            }
            if let current = peak {
                if temp > current.temp {
                    peak = (temp, entry.key)
                }
            } else {
                peak = (temp, entry.key)
            }
        }
        guard let peak else { return nil }
        return ((peak.temp * 10).rounded() / 10, peak.key)
    }

    /// Ambient Temperature (TAOL)
    func readAmbientTemp() -> Float? {
        guard let temp = smc.readFloat(code: ambientKeyCode), temp > 0, temp < 150 else { // sanity check the temp values
            return nil
        }
        return (temp * 10).rounded() / 10
    }

    /// Current RPM Value of all Fans
    func readFanRPMs() -> [Int] {
        fanActualCodes.map { code in
            guard let rpm = smc.readFloat(code: code) else { return 0 }
            return Int(rpm.rounded())
        }
    }

    // MARK: - Writing (requires root)

    /// Set all Fans to Manual Mode  (`F%dmd = 1`)
    func setManualMode() throws {
        for i in 0..<fanCount {
            let modeKey = SMCFanKey.mode(i)
            guard smc.writeKey(modeKey, bytes: [1]) else {
                throw FanControllerError.writeFailed(modeKey)
            }
        }
    }

    /// Set Target RPM per Fan (clamped to Hardware-Min/Max).
    /// Requires calling `setManualMode()` first.
    func setTargetRPMs(_ targets: [Float]) throws {
        for i in 0..<min(fanCount, targets.count) {
            let limits = fanLimits[i]
            guard limits.max > 0 else {
                throw FanControllerError.readFailed(SMCFanKey.maximum(i))
            }
            let clamped = min(max(targets[i], limits.min), limits.max)
            let targetKey = SMCFanKey.target(i)
            guard smc.writeKey(targetKey, bytes: floatToSMCBytes(clamped)) else {
                throw FanControllerError.writeFailed(targetKey)
            }
        }
    }

    /// Set all Fans to Manual Mode and immediately accelerate to 100%.
    func setMax() throws {
        try setManualMode()
        try setTargetRPMs(fanLimits.map(\.max))
    }

    /// Return Fan Control to macOS (Auto Mode)
    func resetAuto() throws {
        var firstError: Error?
        for i in 0..<fanCount {
            let modeKey = SMCFanKey.mode(i)
            if !smc.writeKey(modeKey, bytes: [0]), firstError == nil {
                firstError = FanControllerError.writeFailed(modeKey)
            }
            let targetKey = SMCFanKey.target(i)
            if !smc.writeKey(targetKey, bytes: floatToSMCBytes(0)), firstError == nil {
                firstError = FanControllerError.writeFailed(targetKey)
            }
        }
        if let firstError { throw firstError }
    }
}
