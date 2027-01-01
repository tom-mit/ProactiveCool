//
//  SMCConnection.swift
//  ProactiveCool
//
//  Interface to macOS System Management Controller using IOKit
//

import Foundation
import IOKit

// MARK: - SMC Constants

/// SMC command identifiers for `data8` field
nonisolated enum SMCCommand: UInt8 {
    case readBytes = 5
    case writeBytes = 6
    case getKeyFromIndex = 8
    case readKeyInfo = 9
}

// MARK: - SMC Struct

/// 80-byte structure matching the AppleSMC kernel ABI.
/// All fields (including `vers` and `pLimitData`) must stay intact so the
/// byte offsets match what `IOConnectCallStructMethod` expects.
nonisolated struct SMCParamStruct {
    struct Version {
        var major: UInt8 = 0
        var minor: UInt8 = 0
        var build: UInt8 = 0
        var reserved: UInt8 = 0
        var release: UInt16 = 0
    }

    struct PLimitData {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuPLimit: UInt32 = 0
        var gpuPLimit: UInt32 = 0
        var memPLimit: UInt32 = 0
    }

    struct KeyInfo {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
    }

    var key: UInt32 = 0
    var vers = Version()
    var pLimitData = PLimitData()
    var keyInfo = KeyInfo()
    var padding: UInt16 = 0
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    ) = (
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    )
}

// MARK: - SMC Wiring (IOKit)

/// Direct IOKit interface for the System Management Controller.
/// Reading works without root; writing requires root privileges (`sudo` / LaunchDaemon).
nonisolated final class SMCConnection {
    /// `IOConnectCallStructMethod` selector for `AppleSMC`
    private static let handleIndex: UInt32 = 2

    private let connection: io_connect_t

    init?() {
        var iterator: io_iterator_t = 0
        defer { IOObjectRelease(iterator) }

        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("AppleSMC"),
            &iterator
        ) == kIOReturnSuccess else {
            return nil
        }

        let service = IOIteratorNext(iterator)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess else {
            return nil
        }
        self.connection = conn
    }

    deinit {
        IOServiceClose(connection)
    }

    // MARK: - API

    /// Convert a 4-character ASCII SMC key (e.g. `"TAOL"`) to its big-endian FourCC code.
    static func fourCharCode(_ key: String) -> UInt32 {
        precondition(key.utf8.count == 4, "SMC keys must be exactly 4 characters")
        return key.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    /// Read raw bytes from an SMC key.
    /// Pass `knownSize` (e.g. 4 for `flt `) to skip the extra `readKeyInfo` kernel call.
    func readKey(_ key: String, knownSize: UInt32? = nil) -> [UInt8]? {
        var input = SMCParamStruct()
        var output = SMCParamStruct()

        input.key = Self.fourCharCode(key)

        let dataSize: UInt32
        if let knownSize {
            dataSize = knownSize
        } else {
            input.data8 = SMCCommand.readKeyInfo.rawValue
            guard callSMC(&input, &output) == kIOReturnSuccess, output.result == 0 else {
                return nil
            }
            dataSize = output.keyInfo.dataSize
        }

        guard dataSize > 0, dataSize <= 32 else { return nil }

        input.keyInfo.dataSize = dataSize
        input.data8 = SMCCommand.readBytes.rawValue
        guard callSMC(&input, &output) == kIOReturnSuccess, output.result == 0 else {
            return nil
        }

        return withUnsafeBytes(of: output.bytes) { Array($0.prefix(Int(dataSize))) }
    }

    /// Read a 4-byte IEEE-754 float key (`flt `) in a single SMC kernel call with zero heap allocations.
    func readFloat(code: UInt32) -> Float? {
        var input = SMCParamStruct()
        var output = SMCParamStruct()

        input.key = code
        input.keyInfo.dataSize = 4
        input.data8 = SMCCommand.readBytes.rawValue

        guard callSMC(&input, &output) == kIOReturnSuccess, output.result == 0 else {
            return nil
        }

        return withUnsafeBytes(of: output.bytes) { $0.loadUnaligned(as: Float.self) }
    }

    /// Read a 4-byte IEEE-754 float key (`flt `) by string name in a single SMC kernel call.
    func readFloat(_ key: String) -> Float? {
        readFloat(code: Self.fourCharCode(key))
    }

    /// Write raw bytes to an SMC key (requires root privileges).
    func writeKey(_ key: String, bytes: [UInt8]) -> Bool {
        var input = SMCParamStruct()
        var output = SMCParamStruct()

        // Query key size from SMC before writing
        input.key = Self.fourCharCode(key)
        input.data8 = SMCCommand.readKeyInfo.rawValue
        guard callSMC(&input, &output) == kIOReturnSuccess, output.result == 0 else {
            return false
        }

        let dataSize = output.keyInfo.dataSize
        guard dataSize > 0, dataSize <= 32, bytes.count == Int(dataSize) else {
            return false
        }

        // Write value
        input.data8 = SMCCommand.writeBytes.rawValue
        input.keyInfo.dataSize = dataSize
        withUnsafeMutableBytes(of: &input.bytes) { dest in
            dest.copyBytes(from: bytes)
        }

        guard callSMC(&input, &output) == kIOReturnSuccess else {
            return false
        }

        // IOKit can return kIOReturnSuccess even when the SMC rejects the write
        return output.result == 0
    }

    /// Total number of keys registered in the SMC (`#KEY`)
    func getKeyCount() -> UInt32 {
        guard let bytes = readKey("#KEY"), bytes.count >= 4 else { return 0 }
        return UInt32(bytes[0]) << 24
            | UInt32(bytes[1]) << 16
            | UInt32(bytes[2]) << 8
            | UInt32(bytes[3])
    }

    /// Key name at a given SMC table index
    func getKeyAtIndex(_ index: UInt32) -> String? {
        var input = SMCParamStruct()
        var output = SMCParamStruct()

        input.data8 = SMCCommand.getKeyFromIndex.rawValue
        input.data32 = index

        guard callSMC(&input, &output) == kIOReturnSuccess, output.result == 0 else {
            return nil
        }

        return fourCharString(output.key)
    }

    /// Key metadata (byte size and 4-char type code such as `"flt "`)
    func getKeyInfo(_ key: String) -> (size: UInt32, type: String)? {
        var input = SMCParamStruct()
        var output = SMCParamStruct()

        input.key = Self.fourCharCode(key)
        input.data8 = SMCCommand.readKeyInfo.rawValue

        guard callSMC(&input, &output) == kIOReturnSuccess, output.result == 0 else {
            return nil
        }

        return (output.keyInfo.dataSize, fourCharString(output.keyInfo.dataType))
    }

    // MARK: - Private Funcs

    private func callSMC(_ input: inout SMCParamStruct, _ output: inout SMCParamStruct) -> kern_return_t {
        var outputSize = MemoryLayout<SMCParamStruct>.stride
        return IOConnectCallStructMethod(
            connection,
            Self.handleIndex,
            &input,
            MemoryLayout<SMCParamStruct>.stride,
            &output,
            &outputSize
        )
    }

    private func fourCharString(_ code: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }
}
