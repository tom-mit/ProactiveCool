//
//  SMCKeys.swift
//  ProactiveCool
//
//  SMC Keys - constants and data conversion
//

import Foundation

// MARK: - Fan Keys (M5 Max verified)

nonisolated enum SMCFanKey {
    /// Count of fans
    static let count = "FNum"

    /// Actual RPM (flt, 4B, read-only)
    static func actual(_ fan: Int) -> String { "F\(fan)Ac" }
    /// Target RPM (flt, 4B)
    static func target(_ fan: Int) -> String { "F\(fan)Tg" }
    /// Min RPM (flt, 4B, read-only)
    static func minimum(_ fan: Int) -> String { "F\(fan)Mn" }
    /// Max RPM (flt, 4B, read-only)
    static func maximum(_ fan: Int) -> String { "F\(fan)Mx" }
    /// Mode: 0 = auto, 1 = manual (ui8, 1B – M5 uses lowercase spelling)
    static func mode(_ fan: Int) -> String { "F\(fan)md" }
}

// MARK: - Temperature Keys (M5 Max)

nonisolated enum SMCTempKey {
    /// Ambient temperature sensor (flt, 4B, read-only)
    static let ambient = "TAOL"
}

// MARK: - Data Conversion (4-Byte Little-Endian Float)

/// Convert 4-byte IEEE-754 little-endian SMC bytes to Float
nonisolated func smcBytesToFloat(_ bytes: [UInt8]) -> Float? {
    guard bytes.count == 4 else { return nil }
    return bytes.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
}

/// Convert Float to 4-byte IEEE-754 little-endian SMC bytes
nonisolated func floatToSMCBytes(_ value: Float) -> [UInt8] {
    var v = value
    return withUnsafeBytes(of: &v) { Array($0) }
}
