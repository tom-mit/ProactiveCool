//
//  PeerAuthenticator.swift
//  ProactiveCoolDaemon
//
//  Kernel-verified peer code-signature authentication using LOCAL_PEERTOKEN
//

import Darwin
import Foundation
import Security

enum ClientAuthorizationPolicy: Equatable, CustomStringConvertible {
    case teamID(bundleID: String, teamID: String)
    case cdHash(bundleID: String, cdHashHex: String)

    static let defaultBundleID = "local.ProactiveCool"

    static func teamIDPolicy(bundleID: String, teamID: String) throws -> ClientAuthorizationPolicy {
        try validateBundleID(bundleID)
        guard isValidTeamID(teamID) else {
            throw PeerAuthError.invalidPolicy(
                "Invalid Team ID '\(teamID)' (expected 10 alphanumeric characters)."
            )
        }
        return .teamID(bundleID: bundleID, teamID: teamID)
    }

    static func cdHashPolicy(bundleID: String, cdHashHex: String) throws -> ClientAuthorizationPolicy {
        try validateBundleID(bundleID)
        let normalized = cdHashHex.lowercased()
        guard isValidCDHash(normalized) else {
            throw PeerAuthError.invalidPolicy(
                "Invalid CDHash '\(cdHashHex)' (expected 40 hexadecimal characters)."
            )
        }
        return .cdHash(bundleID: bundleID, cdHashHex: normalized)
    }

    var requirementString: String {
        switch self {
        case .teamID(let bundleID, let teamID):
            return "anchor apple generic and identifier \"\(bundleID)\" and certificate leaf[subject.OU] = \"\(teamID)\""
        case .cdHash(let bundleID, let cdHashHex):
            return "identifier \"\(bundleID)\" and cdhash H\"\(cdHashHex)\""
        }
    }

    var description: String {
        switch self {
        case .teamID(let bundleID, let teamID):
            return "bundle=\(bundleID) team=\(teamID)"
        case .cdHash(let bundleID, let cdHashHex):
            return "bundle=\(bundleID) cdhash=\(cdHashHex)"
        }
    }

    private static func validateBundleID(_ bundleID: String) throws {
        guard !bundleID.isEmpty else {
            throw PeerAuthError.invalidPolicy("Bundle identifier must not be empty.")
        }
        let validChars = bundleID.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, // 0-9
                 0x41...0x5A, // A-Z
                 0x61...0x7A, // a-z
                 0x2E,        // .
                 0x2D,        // -
                 0x5F:        // _
                return true
            default:
                return false
            }
        }
        guard validChars else {
            throw PeerAuthError.invalidPolicy(
                "Invalid bundle identifier '\(bundleID)' (allowed: A-Z, a-z, 0-9, '.', '-', '_')."
            )
        }
    }

    private static func isValidTeamID(_ teamID: String) -> Bool {
        teamID.utf8.count == 10 && teamID.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
                return true
            default:
                return false
            }
        }
    }

    private static func isValidCDHash(_ hex: String) -> Bool {
        hex.utf8.count == 40 && hex.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, 0x61...0x66:
                return true
            default:
                return false
            }
        }
    }
}

enum PeerAuthError: Error, CustomStringConvertible {
    case invalidPolicy(String)
    case requirementCompileFailed(OSStatus)
    case auditTokenUnavailable(Int32)
    case guestCodeLookupFailed(OSStatus)
    case codeValidationFailed(OSStatus, String?)
    case staticCodeLookupFailed(OSStatus)
    case signingInfoLookupFailed(OSStatus)
    case hardenedRuntimeMissing

    var description: String {
        switch self {
        case .invalidPolicy(let detail):
            return "invalid authorization policy: \(detail)"
        case .requirementCompileFailed(let status):
            return "failed to compile code signing requirement (OSStatus \(status))"
        case .auditTokenUnavailable(let code):
            return "failed to read peer audit token (errno \(code): \(String(cString: strerror(code))))"
        case .guestCodeLookupFailed(let status):
            return "SecCodeCopyGuestWithAttributes failed (OSStatus \(status))"
        case .codeValidationFailed(let status, let detail):
            if let detail, !detail.isEmpty {
                return "code signature validation failed (OSStatus \(status)): \(detail)"
            }
            return "code signature validation failed (OSStatus \(status))"
        case .staticCodeLookupFailed(let status):
            return "SecCodeCopyStaticCode failed (OSStatus \(status))"
        case .signingInfoLookupFailed(let status):
            return "SecCodeCopySigningInformation failed (OSStatus \(status))"
        case .hardenedRuntimeMissing:
            return "peer does not have Hardened Runtime enabled"
        }
    }
}

struct PeerAuthenticator {
    let policy: ClientAuthorizationPolicy
    let requireHardenedRuntime: Bool
    private let requirement: SecRequirement

    init(policy: ClientAuthorizationPolicy, requireHardenedRuntime: Bool = true) throws {
        var compiledRequirement: SecRequirement?
        let status = SecRequirementCreateWithString(
            policy.requirementString as CFString,
            SecCSFlags(),
            &compiledRequirement
        )
        guard status == errSecSuccess, let compiledRequirement else {
            throw PeerAuthError.requirementCompileFailed(status)
        }
        self.policy = policy
        self.requireHardenedRuntime = requireHardenedRuntime
        self.requirement = compiledRequirement
    }

    /// Reads the peer PID purely for diagnostic logging (never used for security decisions).
    func peerPID(for clientFD: Int32) -> pid_t {
        var pid: pid_t = -1
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard Darwin.getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0,
              len == socklen_t(MemoryLayout<pid_t>.size) else {
            return -1
        }
        return pid
    }

    /// Verifies the connected Unix-domain socket peer against the configured policy
    /// using the kernel-supplied `LOCAL_PEERTOKEN` audit token.
    func verify(clientFD: Int32) -> Result<pid_t, PeerAuthError> {
        let pid = peerPID(for: clientFD)

        var auditToken = audit_token_t()
        var tokenLen = socklen_t(MemoryLayout<audit_token_t>.size)
        let sockResult = Darwin.getsockopt(
            clientFD,
            SOL_LOCAL,
            LOCAL_PEERTOKEN,
            &auditToken,
            &tokenLen
        )
        guard sockResult == 0, tokenLen == socklen_t(MemoryLayout<audit_token_t>.size) else {
            return .failure(.auditTokenUnavailable(sockResult == 0 ? EPROTO : errno))
        }

        let tokenData = withUnsafeBytes(of: &auditToken) { Data($0) }
        let attributes: [CFString: Any] = [kSecGuestAttributeAudit: tokenData]

        var guestCode: SecCode?
        let guestStatus = SecCodeCopyGuestWithAttributes(
            nil,
            attributes as CFDictionary,
            SecCSFlags(),
            &guestCode
        )
        guard guestStatus == errSecSuccess, let guestCode else {
            return .failure(.guestCodeLookupFailed(guestStatus))
        }

        var unmanagedError: Unmanaged<CFError>?
        let checkStatus = SecCodeCheckValidityWithErrors(
            guestCode,
            SecCSFlags(),
            requirement,
            &unmanagedError
        )
        guard checkStatus == errSecSuccess else {
            let detail: String?
            if let cfError = unmanagedError?.takeRetainedValue() {
                detail = CFErrorCopyDescription(cfError) as String?
            } else if let msg = SecCopyErrorMessageString(checkStatus, nil) {
                detail = msg as String
            } else {
                detail = nil
            }
            return .failure(.codeValidationFailed(checkStatus, detail))
        }

        if requireHardenedRuntime {
            var staticCode: SecStaticCode?
            let staticStatus = SecCodeCopyStaticCode(guestCode, SecCSFlags(), &staticCode)
            guard staticStatus == errSecSuccess, let staticCode else {
                return .failure(.staticCodeLookupFailed(staticStatus))
            }

            var infoCF: CFDictionary?
            let infoStatus = SecCodeCopySigningInformation(staticCode, SecCSFlags(), &infoCF)
            guard infoStatus == errSecSuccess, let info = infoCF as NSDictionary? else {
                return .failure(.signingInfoLookupFailed(infoStatus))
            }

            guard let flagsNumber = info[kSecCodeInfoFlags as String] as? NSNumber,
                  (flagsNumber.uint32Value & SecCodeSignatureFlags.runtime.rawValue) != 0 else {
                return .failure(.hardenedRuntimeMissing)
            }
        }

        return .success(pid)
    }
}
