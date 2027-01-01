//
//  main.swift
//  ProactiveCoolDaemon
//
//  Root Unix-domain socket daemon for Apple M5 Max fan control
//

import Darwin
import Dispatch
import Foundation

// MARK: - Daemon Configuration

/// Central configuration for gradual fan spin-up (default: 75 RPM / 250 ms = 300 RPM/s).
enum FanRampConfig {
    /// RPM increment applied on each ramp tick
    static let stepRPM: Float = 75
    /// Interval between ramp ticks in milliseconds
    static let intervalMs: Int = 250
    /// Hotspot temperature (°C) at or above which the ramp is bypassed for immediate max RPM
    static let bypassTempC: Float = 85.0
}

/// Central configuration for the client heartbeat watchdog.
enum WatchdogConfig {
    /// Seconds without a client `ping` before returning fans to macOS automatic control
    static let timeoutSeconds: Int = 15
}

// MARK: - Daemon Server

final class DaemonServer {
    private enum ActiveMode: Equatable {
        case auto
        case max
        case target(Int)
    }

    private let controller: FanController
    private let ownerUID: uid_t
    private let authenticator: PeerAuthenticator
    private let socketPath: String
    private let queue = DispatchQueue(label: "ProactiveCoolDaemon.server")

    private var serverFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var signalSources: [DispatchSourceSignal] = []
    private var rampTimer: DispatchSourceTimer?
    private var rampTargets: [Float] = []
    private var thermalTimer: DispatchSourceTimer?
    private var thermalRegulator: TargetTempRegulator?
    private var thermalTickCounter: Int = 0
    private var thermalSampleCounter: Int = 0
    private var consecutiveTempReadFailures: Int = 0
    private var lastLoggedRPMs: [Int] = []
    private var lastEmergencyLogged: Bool = false
    private var lastStandbyLogged: Bool = false
    private var watchdogTimer: DispatchSourceTimer?
    private var activeMode: ActiveMode = .auto

    init(
        controller: FanController,
        ownerUID: uid_t,
        authenticator: PeerAuthenticator,
        socketPath: String = DaemonSocket.path
    ) {
        self.controller = controller
        self.ownerUID = ownerUID
        self.authenticator = authenticator
        self.socketPath = socketPath
    }

    func run() throws -> Never {
        guard geteuid() == 0 else {
            throw DaemonServerError.requiresRoot
        }

        // Ignore SIGPIPE process-wide in addition to SO_NOSIGPIPE per socket
        signal(SIGPIPE, SIG_IGN)

        serverFD = try createListeningSocket()
        installSignalHandlers()

        let source = DispatchSource.makeReadSource(fileDescriptor: serverFD, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingClients()
        }
        source.setCancelHandler { [fd = serverFD] in
            if fd >= 0 {
                Darwin.close(fd)
            }
        }
        acceptSource = source
        source.resume()

        log("ProactiveCoolDaemon listening on \(socketPath) (owner UID \(ownerUID), auth: \(authenticator.policy))")
        dispatchMain()
    }

    // MARK: - Socket Setup

    private func createListeningSocket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw DaemonServerError.syscallFailed("socket", errno)
        }

        var succeeded = false
        defer {
            if !succeeded {
                Darwin.close(fd)
            }
        }

        DaemonSocket.configureNoSigPipe(fd)

        // Remove stale socket file if present
        if Darwin.unlink(socketPath) != 0 && errno != ENOENT {
            throw DaemonServerError.syscallFailed("unlink", errno)
        }

        guard var addr = DaemonSocket.makeSockAddr(path: socketPath) else {
            throw DaemonServerError.invalidSocketPath(socketPath)
        }

        // Create socket with restrictive permissions from the start (no race window)
        let previousMask = Darwin.umask(0o077)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let bindErrno = errno
        Darwin.umask(previousMask)

        guard bindResult == 0 else {
            throw DaemonServerError.syscallFailed("bind", bindErrno)
        }

        guard Darwin.chown(socketPath, ownerUID, 0) == 0 else {
            let err = errno
            _ = Darwin.unlink(socketPath)
            throw DaemonServerError.syscallFailed("chown", err)
        }

        guard Darwin.chmod(socketPath, 0o600) == 0 else {
            let err = errno
            _ = Darwin.unlink(socketPath)
            throw DaemonServerError.syscallFailed("chmod", err)
        }

        // Non-blocking listen socket so acceptPendingClients drains cleanly
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            let err = errno
            _ = Darwin.unlink(socketPath)
            throw DaemonServerError.syscallFailed("fcntl(O_NONBLOCK)", err)
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            _ = Darwin.unlink(socketPath)
            throw DaemonServerError.syscallFailed("listen", err)
        }

        succeeded = true
        return fd
    }

    // MARK: - Client Handling

    private func acceptPendingClients() {
        while true {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                // EAGAIN / EWOULDBLOCK: no more pending connections
                break
            }
            handleClient(clientFD)
        }
    }

    private func handleClient(_ clientFD: Int32) {
        defer { Darwin.close(clientFD) }

        // Accepted sockets inherit O_NONBLOCK on macOS; restore blocking mode for timeouts
        let flags = Darwin.fcntl(clientFD, F_GETFL, 0)
        if flags >= 0 && (flags & O_NONBLOCK) != 0 {
            _ = Darwin.fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
        }

        DaemonSocket.configureNoSigPipe(clientFD)
        DaemonSocket.configureTimeouts(clientFD, seconds: 2)

        // Verify peer UID via kernel-enforced credentials
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard Darwin.getpeereid(clientFD, &peerUID, &peerGID) == 0,
              peerUID == 0 || peerUID == ownerUID else {
            log("Rejected unauthorized connection (UID \(peerUID))")
            DaemonSocket.writeAll(DaemonResponse.error("unauthorized").wireLine, to: clientFD)
            return
        }

        // Verify peer code signature via kernel-enforced LOCAL_PEERTOKEN audit token
        if case .failure(let error) = authenticator.verify(clientFD: clientFD) {
            let pid = authenticator.peerPID(for: clientFD)
            log("Rejected unauthorized client (UID \(peerUID), PID \(pid)): \(error)")
            DaemonSocket.writeAll(DaemonResponse.error("unauthorized").wireLine, to: clientFD)
            return
        }

        guard let line = DaemonSocket.readLine(from: clientFD) else {
            DaemonSocket.writeAll(DaemonResponse.error("empty request").wireLine, to: clientFD)
            return
        }

        let response = executeCommand(line)
        DaemonSocket.writeAll(response.wireLine, to: clientFD)
    }

    private func executeCommand(_ line: String) -> DaemonResponse {
        guard let command = DaemonCommand(wireValue: line) else {
            if line.hasPrefix("target:") {
                return .error(
                    "invalid target temperature (allowed: \(TargetTempLimits.minTempC)...\(TargetTempLimits.maxTempC) °C)"
                )
            }
            return .error("unknown command: \(line)")
        }

        do {
            switch command {
            case .max:
                cancelThermalControl()
                try startRampToMax()
                activeMode = .max
                armWatchdog()
                return .ok
            case .target(let tempC):
                cancelRamp()
                try startOrUpdateTargetTemp(tempC)
                activeMode = .target(tempC)
                armWatchdog()
                return .ok
            case .auto:
                cancelWatchdog()
                stopAllControllers()
                activeMode = .auto
                try controller.resetAuto()
                log("Command 'auto' executed")
                return .ok
            case .ping:
                guard activeMode != .auto else {
                    return .error("inactive")
                }
                armWatchdog()
                return .ok
            }
        } catch {
            log("Command '\(command.wireValue)' failed: \(error)")
            return .error("\(error)")
        }
    }

    // MARK: - Gradual Ramp-Up

    private func startRampToMax() throws {
        cancelRamp()

        // Bypass gradual ramp when SoC hotspot is already at or above threshold
        if let peak = controller.readPeakTemp(), peak.temp >= FanRampConfig.bypassTempC {
            try controller.setMax()
            log(String(
                format: "Command 'max': thermal bypass active (%.1f °C >= %.0f °C) – jumping to max",
                peak.temp, FanRampConfig.bypassTempC
            ))
            return
        }

        let currentRPMs = controller.readFanRPMs()
        var targets: [Float] = []
        targets.reserveCapacity(controller.fanCount)

        for i in 0..<controller.fanCount {
            let limits = controller.fanLimits[i]
            let floorRPM = min(max(TargetTempConfig.minActiveRPM, limits.min), limits.max)
            let actual = i < currentRPMs.count ? Float(currentRPMs[i]) : 0
            // Active ProactiveCool fans always run at least at floorRPM (3000 RPM); faster fans step up immediately
            let start = actual >= floorRPM
                ? min(actual + FanRampConfig.stepRPM, limits.max)
                : floorRPM
            targets.append(start)
        }

        try controller.setManualMode()
        try controller.setTargetRPMs(targets)
        rampTargets = targets

        let allAtMax = zip(targets, controller.fanLimits).allSatisfy { $0 >= $1.max }
        if allAtMax {
            log("Command 'max': fans already at maximum")
            return
        }

        log("Command 'max': ramp started (\(targets.map { Int($0) }) RPM, +\(Int(FanRampConfig.stepRPM)) RPM / \(FanRampConfig.intervalMs) ms)")

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .milliseconds(FanRampConfig.intervalMs),
            repeating: .milliseconds(FanRampConfig.intervalMs),
            leeway: .milliseconds(25)
        )
        timer.setEventHandler { [weak self] in
            self?.stepRamp()
        }
        rampTimer = timer
        timer.resume()
    }

    private func stepRamp() {
        var reachedMax = true
        for i in 0..<rampTargets.count {
            let maxRPM = controller.fanLimits[i].max
            let next = min(rampTargets[i] + FanRampConfig.stepRPM, maxRPM)
            rampTargets[i] = next
            if next < maxRPM {
                reachedMax = false
            }
        }

        do {
            try controller.setTargetRPMs(rampTargets)
        } catch {
            log("Warning: ramp step failed: \(error)")
            cancelRamp()
            return
        }

        if reachedMax {
            log("Ramp complete: all fans at maximum (\(rampTargets.map { Int($0) }) RPM)")
            cancelRamp()
        }
    }

    private func cancelRamp() {
        if let timer = rampTimer {
            timer.setEventHandler {}
            timer.cancel()
            rampTimer = nil
        }
        rampTargets.removeAll(keepingCapacity: true)
    }

    // MARK: - Target-Temperature Control

    private func startOrUpdateTargetTemp(_ targetTempC: Int) throws {
        if thermalRegulator != nil {
            // Update target and proportional desired RPMs immediately from the latest filtered
            // temperature without blocking the socket reply on an SMC scan or skewing PI `dt`.
            thermalRegulator?.setTargetTemp(targetTempC)
            log("Command 'target:\(targetTempC)': updated target temperature to \(targetTempC) °C")
            return
        }

        let currentRPMs = controller.readFanRPMs().map(Float.init)
        var regulator = TargetTempRegulator(
            targetTempC: targetTempC,
            fanLimits: controller.fanLimits,
            initialRPMs: currentRPMs
        )

        var initialSnapshot: ThermalRegulatorSnapshot?
        if let peak = controller.readPeakTemp() {
            let dt = Float(regulator.config.thermalIntervalMs) / 1000.0
            initialSnapshot = regulator.updateThermal(rawTempC: peak.temp, dt: dt)
        }

        if regulator.isStandby {
            try controller.resetAuto()
        } else {
            try controller.setManualMode()
            try controller.setTargetRPMs(regulator.currentRPMs)
        }

        thermalTickCounter = 0
        thermalSampleCounter = 0
        consecutiveTempReadFailures = 0
        lastLoggedRPMs = regulator.currentRPMs.map { Int($0.rounded()) }
        lastEmergencyLogged = false
        lastStandbyLogged = regulator.isStandby

        if let initialSnapshot {
            logThermalStatus(initialSnapshot, rpms: regulator.currentRPMs, force: true)
        }

        thermalRegulator = regulator

        let initialState = regulator.isStandby
            ? "standby (< \(Int(regulator.config.fanOffTempC)) °C)"
            : "\(regulator.currentRPMs.map { Int($0.rounded()) }) RPM"
        log(
            "Command 'target:\(targetTempC)': started (\(initialState), " +
            "floor \(Int(TargetTempConfig.minActiveRPM)) RPM, off < \(Int(regulator.config.fanOffTempC)) °C / " +
            "on >= \(Int(regulator.config.fanOnTempC)) °C, deadband \(targetTempC - 2)...\(targetTempC) °C, " +
            "emergency \(Int(regulator.config.emergencyTempC)) °C)"
        )

        let stepMs = regulator.config.rpmStepIntervalMs
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .milliseconds(stepMs),
            repeating: .milliseconds(stepMs),
            leeway: .milliseconds(25)
        )
        timer.setEventHandler { [weak self] in
            self?.tickThermalControl()
        }
        thermalTimer = timer
        timer.resume()
    }

    private func tickThermalControl() {
        guard let config = thermalRegulator?.config else {
            cancelThermalControl()
            return
        }

        thermalTickCounter += 1
        if thermalTickCounter >= config.rpmStepsPerThermalSample {
            thermalTickCounter = 0
            guard sampleThermal(forceLog: false) else {
                return
            }
        }

        let stepDt = Float(config.rpmStepIntervalMs) / 1000.0
        guard let nextRPMs = thermalRegulator?.stepRPMs(dt: stepDt) else {
            return
        }

        do {
            try controller.setTargetRPMs(nextRPMs)
        } catch {
            log("Warning: thermal control write failed (\(error)) – returning to macOS automatic control")
            cancelWatchdog()
            cancelThermalControl()
            activeMode = .auto
            try? controller.resetAuto()
        }
    }

    /// Reads hotspot temperature and updates regulator target RPMs.
    /// Returns `false` if regulation was aborted due to consecutive sensor failures.
    @discardableResult
    private func sampleThermal(forceLog: Bool) -> Bool {
        guard let config = thermalRegulator?.config else { return false }

        guard let peak = controller.readPeakTemp() else {
            consecutiveTempReadFailures += 1
            log("Warning: failed to read hotspot temperature (\(consecutiveTempReadFailures)/\(config.maxConsecutiveReadFailures))")
            if consecutiveTempReadFailures >= config.maxConsecutiveReadFailures {
                log("Error: repeated temperature read failures – returning fans to macOS automatic control")
                cancelWatchdog()
                cancelThermalControl()
                activeMode = .auto
                try? controller.resetAuto()
                return false
            }
            return true
        }

        consecutiveTempReadFailures = 0
        thermalSampleCounter += 1

        let wasStandby = thermalRegulator?.isStandby ?? false
        let dt = Float(config.thermalIntervalMs) / 1000.0
        guard let snapshot = thermalRegulator?.updateThermal(rawTempC: peak.temp, dt: dt),
              let rpms = thermalRegulator?.currentRPMs else {
            return false
        }

        if snapshot.isStandby != wasStandby {
            do {
                if snapshot.isStandby {
                    try controller.resetAuto()
                } else {
                    try controller.setManualMode()
                    try controller.setTargetRPMs(rpms)
                }
            } catch {
                log("Warning: thermal standby transition failed (\(error)) – returning to macOS automatic control")
                cancelWatchdog()
                cancelThermalControl()
                activeMode = .auto
                try? controller.resetAuto()
                return false
            }
        }

        logThermalStatus(snapshot, rpms: rpms, force: forceLog)
        return true
    }

    private func logThermalStatus(_ snapshot: ThermalRegulatorSnapshot, rpms: [Float], force: Bool) {
        let roundedRPMs = rpms.map { Int($0.rounded()) }
        let maxRPMDelta = zip(roundedRPMs, lastLoggedRPMs).map { abs($0 - $1) }.max() ?? 0
        let emergencyChanged = snapshot.isEmergencyActive != lastEmergencyLogged
        let standbyChanged = snapshot.isStandby != lastStandbyLogged
        let periodic = thermalSampleCounter > 0 && thermalSampleCounter % 10 == 0

        guard force || emergencyChanged || standbyChanged || periodic || maxRPMDelta >= 150 else {
            return
        }

        lastLoggedRPMs = roundedRPMs
        lastEmergencyLogged = snapshot.isEmergencyActive
        lastStandbyLogged = snapshot.isStandby
        let statusTag: String
        if snapshot.isEmergencyActive {
            statusTag = " [EMERGENCY]"
        } else if snapshot.isStandby {
            statusTag = " [STANDBY]"
        } else {
            statusTag = ""
        }
        log(String(
            format: "Target %d °C: raw=%.1f °C filt=%.1f °C I=%.2f u=%.2f rpm=%@%@",
            snapshot.targetTempC,
            snapshot.rawTempC,
            snapshot.filteredTempC,
            snapshot.integral,
            snapshot.desiredNormalizedOutput,
            "\(roundedRPMs)",
            statusTag
        ))
    }

    private func cancelThermalControl() {
        if let timer = thermalTimer {
            timer.setEventHandler {}
            timer.cancel()
            thermalTimer = nil
        }
        thermalRegulator = nil
        thermalTickCounter = 0
        thermalSampleCounter = 0
        consecutiveTempReadFailures = 0
        lastLoggedRPMs.removeAll(keepingCapacity: true)
        lastEmergencyLogged = false
        lastStandbyLogged = false
    }

    private func stopAllControllers() {
        cancelRamp()
        cancelThermalControl()
    }

    // MARK: - Heartbeat Watchdog

    private func armWatchdog() {
        cancelWatchdog()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .seconds(WatchdogConfig.timeoutSeconds),
            leeway: .milliseconds(500)
        )
        timer.setEventHandler { [weak self] in
            self?.handleWatchdogTimeout()
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func cancelWatchdog() {
        if let timer = watchdogTimer {
            timer.setEventHandler {}
            timer.cancel()
            watchdogTimer = nil
        }
    }

    private func handleWatchdogTimeout() {
        guard activeMode != .auto else { return }

        log("Watchdog timeout (\(WatchdogConfig.timeoutSeconds)s without heartbeat) – resetting fans to macOS automatic control")
        cancelWatchdog()
        stopAllControllers()
        activeMode = .auto

        do {
            try controller.resetAuto()
        } catch {
            log("Warning: watchdog resetAuto failed: \(error)")
        }
    }

    // MARK: - Shutdown & Signals

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler { [weak self] in
                self?.shutdown(signal: sig)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func shutdown(signal sig: Int32) -> Never {
        log("Received signal \(sig) – resetting fans to macOS automatic control and exiting...")
        cancelWatchdog()
        stopAllControllers()
        activeMode = .auto
        acceptSource?.cancel()
        acceptSource = nil
        _ = Darwin.unlink(socketPath)

        do {
            try controller.resetAuto()
            log("Fans successfully returned to macOS automatic control.")
        } catch {
            log("Warning: resetAuto during shutdown failed: \(error)")
        }

        Darwin.exit(0)
    }

    private func log(_ message: String) {
        fputs("\(message)\n", stderr)
    }
}

enum DaemonServerError: Error, CustomStringConvertible {
    case requiresRoot
    case invalidSocketPath(String)
    case syscallFailed(String, Int32)

    var description: String {
        switch self {
        case .requiresRoot:
            return "ProactiveCoolDaemon requires root privileges (launchd / sudo)."
        case .invalidSocketPath(let path):
            return "Invalid socket path: \(path)"
        case .syscallFailed(let name, let code):
            let text = String(cString: strerror(code))
            return "\(name) failed: \(text) (errno \(code))"
        }
    }
}

// MARK: - Entry Point

private let usageText = """
Usage:
  ProactiveCoolDaemon --owner-uid <UID> [--client-bundle-id <BUNDLE_ID>] --client-team-id <TEAM_ID>
  ProactiveCoolDaemon --owner-uid <UID> [--client-bundle-id <BUNDLE_ID>] --client-cdhash <40-HEX-CDHASH>

Options:
  --owner-uid <UID>               Non-root UID allowed to connect (required)
  --client-bundle-id <BUNDLE_ID>  Allowed client bundle identifier (default: \(ClientAuthorizationPolicy.defaultBundleID))
  --client-team-id <TEAM_ID>      Apple Developer Team ID for signed client builds (mutually exclusive with --client-cdhash)
  --client-cdhash <HEX>           40-character SHA-256 CDHash for ad-hoc client builds (mutually exclusive with --client-team-id)
"""

private func parseLaunchOptions(arguments: [String]) throws -> (ownerUID: uid_t, policy: ClientAuthorizationPolicy) {
    var ownerUID: uid_t?
    var bundleID = ClientAuthorizationPolicy.defaultBundleID
    var teamID: String?
    var cdHash: String?

    var index = 0
    while index < arguments.count {
        let flag = arguments[index]
        guard index + 1 < arguments.count else {
            throw PeerAuthError.invalidPolicy("Missing value for option '\(flag)'.")
        }
        let value = arguments[index + 1]
        index += 2

        switch flag {
        case "--owner-uid":
            guard ownerUID == nil, let parsed = UInt32(value) else {
                throw PeerAuthError.invalidPolicy("Invalid or duplicate --owner-uid value '\(value)'.")
            }
            ownerUID = uid_t(parsed)
        case "--client-bundle-id":
            bundleID = value
        case "--client-team-id":
            guard teamID == nil else {
                throw PeerAuthError.invalidPolicy("Duplicate --client-team-id option.")
            }
            teamID = value
        case "--client-cdhash":
            guard cdHash == nil else {
                throw PeerAuthError.invalidPolicy("Duplicate --client-cdhash option.")
            }
            cdHash = value
        default:
            throw PeerAuthError.invalidPolicy("Unknown option '\(flag)'.")
        }
    }

    guard let ownerUID else {
        throw PeerAuthError.invalidPolicy("Missing required option --owner-uid.")
    }

    let policy: ClientAuthorizationPolicy
    switch (teamID, cdHash) {
    case (.some(let team), .none):
        policy = try ClientAuthorizationPolicy.teamIDPolicy(bundleID: bundleID, teamID: team)
    case (.none, .some(let hash)):
        policy = try ClientAuthorizationPolicy.cdHashPolicy(bundleID: bundleID, cdHashHex: hash)
    case (.some, .some):
        throw PeerAuthError.invalidPolicy("--client-team-id and --client-cdhash are mutually exclusive.")
    case (.none, .none):
        throw PeerAuthError.invalidPolicy("Specify either --client-team-id or --client-cdhash.")
    }

    return (ownerUID, policy)
}

do {
    let options = try parseLaunchOptions(arguments: Array(CommandLine.arguments.dropFirst()))
    let authenticator = try PeerAuthenticator(policy: options.policy)
    let controller = try FanController()
    let server = DaemonServer(
        controller: controller,
        ownerUID: options.ownerUID,
        authenticator: authenticator
    )
    try server.run()
} catch let authError as PeerAuthError {
    fputs("Error: \(authError)\n\n\(usageText)\n", stderr)
    exit(1)
} catch {
    fputs("Error: \(error)\n", stderr)
    exit(1)
}
