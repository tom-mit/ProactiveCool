<p align="center">
  <img src="docs/AppIcon-iOS-Default-256@1x.png" alt="ProactiveCool app icon" width="25%">
</p>

<h1 align="center">ProactiveCool</h1>

A minimal, native macOS menu bar thermal monitor and fan controller built specifically for and verified on **Apple M5 Max** MacBook Pro (may work on other M5 and newer systems; not compatible with M4 and older).

## Features

<table cellpadding="12">
  <tr>
    <td valign="top">
      <p><strong>Compact two-line menu bar widget</strong></p>
      <p>Transparent template rendering that adapts automatically to light and dark macOS menu bars.</p>
      <ul>
        <li><strong>Top line:</strong> <code>core | ambient</code> — the hottest SoC die sensor in °C alongside the <code>TAOL</code> ambient sensor.</li>
        <li><strong>Bottom line:</strong> Speed of the faster of the two cooling fans.</li>
      </ul>
    </td>
    <td align="center" valign="middle" width="180">
      <img src="docs/MenuBar.png" alt="Menu bar widget showing core and ambient temperatures and fan speed" width="160">
    </td>
  </tr>
  <tr>
    <td valign="top">
      <p><strong>Two active control modes</strong> — switchable live in the popover, persisted across launches:</p>
      <ul>
        <li><strong>Full Power (<code>max</code>):</strong> Smooth fan spin-up (<code>+300 RPM/s</code>) starting from at least a <code>3000 RPM</code> active floor. If the SoC hotspot is already <strong>≥ 85 °C</strong>, the ramp is bypassed and fans jump straight to max RPM.</li>
        <li><strong>Target Temp (<code>target:&lt;tempC&gt;</code>):</strong> Configurable hotspot target between <strong>60 °C and 85 °C</strong> (default <code>70 °C</code>), regulated autonomously inside the daemon via an EMA-filtered asymmetric PI controller (<code>[target - 2, target]</code> deadband, <code>3000 RPM</code> floor, low-temp standby hysteresis <code>&lt; 50 °C</code> off / <code>≥ 53 °C</code> on, <code>+300 / -75 RPM/s</code> slew-rate limiting, and a <code>≥ 87 °C</code> emergency ramp latch). Live slider changes are debounced (<code>200 ms</code>) and serialized in the background.</li>
      </ul>
    </td>
    <td align="center" valign="middle" width="300">
      <img src="docs/popover.png" alt="Control popover with Full Power and Target Temp modes" width="280">
    </td>
  </tr>
</table>

- **All-sensor hotspot detection:** Dynamically discovers every active CPU and GPU die sensor on the M5 Max SoC at startup (~110 sensors) and continuously reports the **maximum (hotspot)** reading.
- **Passwordless fan control:** Cleanly switches between active ProactiveCool control and Apple's automatic thermal management via a privilege-separated root LaunchDaemon. `sudo` is only required for initial setup.
- **Multi-layer fail-safe reset (Watchdog + `SIGTERM` + sensor fallback):**
  - Clean exit (`Quit ⌘Q` or `SIGTERM` to `ProactiveCool.app`) hands fans back to macOS immediately.
  - While ProactiveCool control is active (`Full Power` or `Target Temp`), `ProactiveCool.app` sends a heartbeat every **5 s**. If the app crashes, hangs, or is force-killed (`SIGKILL`), the daemon's **15 s heartbeat watchdog** automatically returns fans to macOS automatic control.
  - In `Target Temp` mode, **5 consecutive SMC temperature read failures** or any SMC write error also automatically fail safe to macOS automatic control.
  - Daemon shutdown (`SIGTERM` / `SIGINT`) likewise resets fans to automatic control and removes the socket.

---

## Installation

### Option A: Prebuilt Release (GitHub Releases, no Xcode required)

Release archives are built automatically by GitHub Actions and ad-hoc signed.

1. Download and unzip `ProactiveCool-vX.Y.Z-arm64.zip` from GitHub Releases.
2. Move `ProactiveCool.app` to `/Applications` and remove the Gatekeeper quarantine attribute once:
   ```bash
   xattr -dr com.apple.quarantine /Applications/ProactiveCool.app
   ```
   Alternatively, open *System Settings → Privacy & Security* and click *Open Anyway*.
3. From inside the extracted folder, install the prebuilt daemon (pins the app's `CDHash`):
   ```bash
   ./install-daemon.sh
   ```
4. Launch `/Applications/ProactiveCool.app`.

> **Updating:** Ad-hoc builds produce a new `CDHash` on every release. Re-run `./install-daemon.sh` after replacing `/Applications/ProactiveCool.app` so the daemon authorizes the new app binary.

---

### Option B: Build from Source

#### 1. Build & Install `ProactiveCool.app`

Install the app first so the daemon installer can inspect its code signature (Team ID for signed builds, or exact CDHash for ad-hoc builds):

```bash
xcodebuild -project ProactiveCool.xcodeproj -scheme ProactiveCool \
  -configuration Release -derivedDataPath build \
  CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" CODE_SIGN_IDENTITY="-"

cp -R build/Build/Products/Release/ProactiveCool.app /Applications/ProactiveCool.app
rm -rf build
open /Applications/ProactiveCool.app
```

> **Local Xcode signing (optional):** For automatic signing in Xcode without modifying the project file, copy the template and add your Team ID:
> ```bash
> cp Config/Local.xcconfig.example Config/Local.xcconfig
> ```
> `Config/Local.xcconfig` is gitignored, so fresh clones and CI continue to build out-of-the-box with ad-hoc signing (`-`).

- **Menu bar position:** Hold `⌘` and drag the widget to your preferred spot; macOS remembers the position across launches.
- **Launch at login (optional):** Add `/Applications/ProactiveCool.app` in *System Settings → General → Login Items & Extensions*.

#### 2. Install the Root Daemon

Run the helper script from the repository root. It verifies `/Applications/ProactiveCool.app` (Hardened Runtime + Team ID or CDHash), builds a Release binary of `ProactiveCoolDaemon`, installs it to `/usr/local/bin/ProactiveCoolDaemon`, creates `/Library/LaunchDaemons/local.ProactiveCoolDaemon.plist` scoped to your user UID and app signature, and starts it via `launchd`:

> **Tip:** Inspect [scripts/install-daemon.sh](scripts/install-daemon.sh) before running. It is a plain shell script with no external dependencies.

```bash
./scripts/install-daemon.sh
```

To point at an app bundle in a custom location, pass `--app /path/to/ProactiveCool.app`.

> **Ad-hoc build updates:** If you use ad-hoc builds (without a Team ID), every rebuild produces a new CDHash. Re-run `./scripts/install-daemon.sh` after updating `/Applications/ProactiveCool.app` so the daemon pins the new binary hash.

<details>
<summary>Manual daemon installation (if you prefer not to run the script)</summary>

```bash
# 1. Inspect the installed app's signature (note Identifier and either TeamIdentifier or CDHash)
codesign -dv --verbose=4 /Applications/ProactiveCool.app 2>&1 | grep -E '^(Identifier=|TeamIdentifier=|CDHash=|CodeDirectory )'

# 2. Build Release binary
xcodebuild -project ProactiveCool.xcodeproj -scheme ProactiveCoolDaemon \
  -configuration Release -derivedDataPath build \
  CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" CODE_SIGN_IDENTITY="-"

# 3. Install binary (root:wheel, 0755)
sudo mkdir -p /usr/local/bin
sudo install -o root -g wheel -m 755 build/Build/Products/Release/ProactiveCoolDaemon /usr/local/bin/ProactiveCoolDaemon

# 4. Create LaunchDaemon plist for your UID and app signature (root:wheel, 0644)
#    Use --client-team-id <TEAM_ID> for signed builds, or --client-cdhash <40-HEX-CDHASH> for ad-hoc builds.
MY_UID=$(id -u)
CLIENT_BUNDLE_ID="local.ProactiveCool"
AUTH_FLAG="--client-cdhash"
AUTH_VALUE="<40-HEX-CDHASH>"

cat <<EOF | sudo tee /Library/LaunchDaemons/local.ProactiveCoolDaemon.plist >/dev/null
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>local.ProactiveCoolDaemon</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/local/bin/ProactiveCoolDaemon</string>
        <string>--owner-uid</string>
        <string>${MY_UID}</string>
        <string>--client-bundle-id</string>
        <string>${CLIENT_BUNDLE_ID}</string>
        <string>${AUTH_FLAG}</string>
        <string>${AUTH_VALUE}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardErrorPath</key>
    <string>/var/log/ProactiveCoolDaemon.log</string>
</dict>
</plist>
EOF
sudo chown root:wheel /Library/LaunchDaemons/local.ProactiveCoolDaemon.plist
sudo chmod 644 /Library/LaunchDaemons/local.ProactiveCoolDaemon.plist

# 5. Load daemon and verify socket permissions
sudo launchctl bootstrap system /Library/LaunchDaemons/local.ProactiveCoolDaemon.plist
sleep 1 && ls -la /var/run/ProactiveCoolDaemon.sock

# 6. Remove build directory
rm -rf build
```

</details>

---

## Uninstallation

Remove the daemon completely (stops the daemon, resets fans to Apple automatic control, and deletes the plist, binary, socket, and log):

```bash
# From an extracted release archive:
./uninstall-daemon.sh

# Or from a source clone:
./scripts/uninstall-daemon.sh
```

Then delete the app bundle:

```bash
rm -rf /Applications/ProactiveCool.app
```

---

## Architecture & Design

### 1. Privilege Separation: Widget vs. Root Daemon

macOS allows unprivileged processes to **read** from `AppleSMC` via IOKit, while **writing** fan control keys requires `root` privileges. ProactiveCool splits these responsibilities into two small binaries sharing a common `Shared/` SMC layer:

- **`ProactiveCool.app` (unprivileged user process):** Runs as a menu bar agent (`LSUIElement = YES`), reads temperatures and RPMs directly from `AppleSMC` off the main thread (zero-allocation single-call float reads every 3 s with timer coalescing), renders the menu bar widget only when displayed values change, and reconciles control commands (`max`, `target:<tempC>`, `auto`) serially via a single background sync loop in `AppModel` (with `200 ms` debouncing for slider updates and 5 s heartbeats while active).
- **`ProactiveCoolDaemon` (root `LaunchDaemon`):** Holds no UI and no CLI subcommands; exposes only `max`, `target:<tempC>`, `auto`, and `ping` over a Unix-domain socket at `/var/run/ProactiveCoolDaemon.sock`, runs the gradual ramp-up timer, the `TargetTempRegulator` control loop, and the 15 s heartbeat watchdog on its serial queue, and enforces both `getpeereid()` UID checks and kernel-verified `LOCAL_PEERTOKEN` code-signature authentication (Team ID or pinned CDHash + Hardened Runtime).

```mermaid
flowchart LR
    subgraph UserSpace["User Session (Unprivileged)"]
        App["ProactiveCool.app\n(MenuBarExtra + Popover\n+ SIGTERM Handler)"]
        Reader["SensorReader Actor\n(3s Background Polling)"]
        Client["DaemonClient\n(Serial Sync: max / target / auto\n+ 5s ping)"]
        App --> Reader
        App --> Client
    end

    subgraph RootSpace["System Domain (root LaunchDaemon)"]
        Sock["/var/run/ProactiveCoolDaemon.sock\n(0600, owned by user UID)"]
        Daemon["ProactiveCoolDaemon\n(UID + LOCAL_PEERTOKEN Code-Sig Auth\n+ Ramp / PI Regulator + 15s Watchdog)"]
        Sock --> Daemon
    end

    subgraph Kernel["macOS Kernel (IOKit)"]
        SMC["AppleSMC\n(80-byte SMCParamStruct)"]
    end

    Reader -- "Read-only SMC calls\n(Peak Die Temp, TAOL, Fan RPMs)" --> SMC
    Client -- "max / target:<°C> / auto / ping\n(line protocol)" --> Sock
    Daemon -- "Privileged SMC writes\n(F0md/F1md, F0Tg/F1Tg)\n+ 1 Hz hotspot read in Target mode" --> SMC
```

### 2. All-Sensor Hotspot Aggregation & Polling Pipeline

Because CPU and GPU share a unified SoC package and the same heatsink/fan assembly, ProactiveCool only tracks the **single hottest die sensor across the entire package**.

At startup, `FanController` enumerates the SMC key table once, filters for CPU/GPU die prefixes (`TC*`, `Tp*`, `Tg*`) with 4-byte float type (`"flt "`) and plausible initial readings (`0 < temp < 150`), and caches the active sensor list (~110 precomputed FourCC codes). During polling, every cached key is read in a **single SMC kernel call** (`readFloat(code:)` skips the redundant `readKeyInfo` lookup), and only the peak value is used alongside `TAOL` (ambient) and current fan RPMs.

```mermaid
flowchart TD
    Start["App Launch: FanController.init()"] --> Enum["Enumerate SMC Key Table (#KEY)"]
    Enum --> Filter["Filter keys: prefix TC / Tp / Tg\nand type == 'flt ' (4 bytes)\nand 0 < temp < 150"]
    Filter --> Cache["Cache active dieTempKeys + FourCC codes\n(~110 CPU & GPU die sensors)\n+ fanLimits (F0Mn/Mx, F1Mn/Mx)"]

    Cache --> Loop["Every 3s on Background Actor\n(500 ms timer coalescing)"]
    Loop --> ReadDie["Read all cached dieTempKeys\n(single-call zero-alloc readFloat)"]
    ReadDie --> Max["Compute Peak Hotspot\nmax(temp) + sensor key"]
    Loop --> ReadAmb["Read TAOL\n(Ambient Temperature)"]
    Loop --> ReadRPM["Read F0Ac / F1Ac\n(Actual Fan RPMs)"]

    Max --> Render["Compare with last displayed text"]
    ReadAmb --> Render
    ReadRPM --> Render

    Render -- "Changed" --> Draw["Render transparent template NSImage\nTop: core | ambient\nBottom: max RPM"]
    Render -- "Unchanged" --> Wait["Skip redraw -> wait 3s"]
    Draw --> Wait
    Wait --> Loop
```

### 3. Fan Control Modes, Thermal Regulation & Watchdog

All active fan control runs autonomously on `ProactiveCoolDaemon`'s serial dispatch queue, arms the 15 s heartbeat watchdog, and replies `"ok\n"` immediately so the UI never blocks.

#### Full Power (`max`)
- **Thermal Bypass (`≥ 85 °C`):** A hotspot already at or above `85 °C` skips the ramp and jumps straight to maximum RPM.
- **Smooth Acceleration (`300 RPM/s`):** Below `85 °C`, the daemon reads each fan's current RPM once. Fans below `3000 RPM` start at the active floor (`3000 RPM`, clamped to hardware limits), while faster fans step up immediately from their current speed. A `DispatchSourceTimer` then increments each fan's target by **`+75 RPM` every `250 ms`** (configurable via `FanRampConfig` in `ProactiveCoolDaemon/main.swift`) until `maxRPM` is reached (~16 s from `3000 RPM`) and stops itself.

#### Target Temp (`target:<tempC>`, `60–85 °C`)
- **Bumpless Handoff & `3000 RPM` Floor:** Starts from each fan's current RPM (clamped to `[3000, maxRPM]`) and initializes the PI integral to the matching normalized output so switching from `Full Power` or idle never causes abrupt speed jumps.
- **EMA-Filtered Asymmetric PI (`1 Hz` thermal sampling):** Smooths hotspot readings with `emaAlpha = 0.30` and regulates around an internal setpoint of `target - 1 °C` with a `[target - 2, target]` deadband (making the user's chosen target the hard upper boundary). Above `target`, stronger upward gains (`kpUp = 0.05`, `kiUp = 0.015`) respond quickly; below `target - 2 °C`, gentler downward gains (`kpDown = 0.015`, `kiDown = 0.004`) allow quiet decay; inside the deadband, the integral freezes and fan speed holds steady.
- **Asymmetric Slew-Rate Limiting (`250 ms` ticks):** Steps `F%dTg` toward the regulator's desired RPM at up to **`+300 RPM/s`** upward and **`-75 RPM/s`** downward.
- **Non-Blocking Live Target Updates:** Sending `target:<tempC>` while Target Temp mode is already active updates the setpoint and immediately refreshes proportional `desiredRPMs` from the latest filtered temperature without performing a blocking SMC sensor scan or advancing the PI `dt` step. Combined with `AppModel`'s serial command reconciliation (which only locks toggles during explicit power/mode switches, not slider updates), moving the slider never causes UI flicker or dropped toggle clicks.
- **Low-Temp Standby Hysteresis (`< 50 °C` / `≥ 53 °C`):** When the filtered hotspot drops strictly below `50 °C`, the regulator hands fans back to macOS automatic control for silent idle; once it reaches `≥ 53 °C`, regulation resumes cleanly from the `3000 RPM` active floor.
- **Emergency Acceleration (`≥ 87 °C`):** If the filtered hotspot reaches `≥ 87 °C`, the regulator latches emergency mode and accelerates at `+300 RPM/s` toward `maxRPM` until filtered temperature stays `< 87 °C` for `1 s`, syncing the integral to current fan speed for a bumpless handoff back to PI control.

#### Heartbeat Watchdog & Cancellation
- **Heartbeat Watchdog (`5 s` / `15 s`):** While either active mode is running, `ProactiveCool.app` sends `ping` every 5 s. Each `ping` resets the daemon's 15 s timer (`WatchdogConfig`). If the app is killed, crashes, or hangs for 15 s, the daemon cancels any active ramp/regulator and calls `resetAuto()`. If the daemon was restarted externally, `ping` replies `err:inactive` so the app automatically resyncs its toggle to Auto.
- **Race-Free Cancellation:** Sending `auto` (or `SIGTERM`/`SIGINT`) cancels the watchdog, ramp timer, and thermal control loop on the same serial queue before calling `resetAuto()`.

```mermaid
flowchart TD
    Cmd["Daemon receives command"] --> Mode{"Command type?"}

    Mode -- "'max'" --> CancelT["Cancel thermal regulator\n+ arm 15s watchdog"]
    CancelT --> CheckTemp{"Hotspot >= 85 °C?"}
    CheckTemp -- "Yes (Thermal Bypass)" --> JumpMax["setManualMode() + setTargetRPMs(max)\nReply 'ok' immediately"]
    CheckTemp -- "No" --> RampInit["Start at max(3000 RPM, current + 75)\nReply 'ok' immediately"]
    RampInit --> RampTick["Every 250 ms: +75 RPM (+300 RPM/s)\nuntil maxRPM -> stop timer"]

    Mode -- "'target:<60..85>'" --> CancelR["Cancel ramp + arm 15s watchdog"]
    CancelR --> Active{"Regulator already\nrunning?"}
    Active -- "Yes (Live Update)" --> LiveSet["Update targetTempC + refresh proportional\ndesiredRPMs from filteredTempC (no SMC read)\nReply 'ok' immediately"]
    Active -- "No (Start)" --> RegInit["Bumpless init (floor 3000 RPM)\n+ setManualMode() + initial F%dTg\nReply 'ok' immediately"]
    RegInit --> RegLoop["250 ms slew tick (+300 / -75 RPM/s)\n+ 1 Hz SMC hotspot read & asymmetric PI\n(>= 87 °C emergency latch; 5 read failures -> auto)"]

    JumpMax --> Watch{"'ping' within 15s?"}
    RampTick --> Watch
    LiveSet --> Watch
    RegLoop --> Watch
    Watch -- "Yes ('ping')" --> Rearm["Reset 15s watchdog timer"] --> Watch
    Watch -- "No (Timeout / Crash / SIGKILL)" --> Reset["Cancel controllers + resetAuto()\nReturn control to macOS"]
```

### M5 Max Hardware Specifics

Verified directly against an Apple M5 Max SMC key dump:

- **Fans:** `FNum = 2`, operating range `2317–7826 RPM` (`0 RPM` at idle; ProactiveCool enforces a `3000 RPM` floor whenever manual control is active).
- **Fan mode key:** `F0md` / `F1md` (`ui8`: `0` = auto, `1` = manual).
- **No `Ftst` unlock:** Unlike M1–M4 Macs, the M5 Max does not require writing `Ftst = 1` or polling with sleep delays before switching to manual mode.
- **Float format:** Temperature and RPM keys use 4-byte little-endian floats (`"flt "`), allowing direct single-call reads.

### Security Model

- The GUI app never runs with elevated privileges.
- The daemon creates `/var/run/ProactiveCoolDaemon.sock` inside root-owned `/var/run` using `umask(0o077)` → `bind` → `chown(ownerUID, 0)` → `chmod(0o600)` so no other local user can connect.
- Every incoming connection is verified via `getpeereid()` to ensure the peer UID is either `0` or the configured `ownerUID`.
- In addition to UID checks, the daemon retrieves the kernel-supplied peer audit token (`LOCAL_PEERTOKEN`) and verifies the connecting process via `Security.framework` (`SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidityWithErrors`) — preventing other apps, scripts, or CLI tools running under your user account from issuing daemon commands:
  - **Signed builds (Team ID present):** Enforces `anchor apple generic and identifier "<bundle-id>" and certificate leaf[subject.OU] = "<TEAM_ID>"`. App updates signed with the same team keep working without reinstalling the daemon.
  - **Ad-hoc / CI builds (no Developer ID):** Enforces `identifier "<bundle-id>" and cdhash H"<40-hex-cdhash>"`, pinning the exact binary hash in the root-owned LaunchDaemon plist. Rebuilding the app changes its CDHash, so re-run `./scripts/install-daemon.sh` after updating an ad-hoc build.
- In both modes, the daemon requires Hardened Runtime (`kSecCodeSignatureRuntime`) on the client binary to guard against `DYLD_INSERT_LIBRARIES` and code injection, and refuses to start without an explicit `--client-team-id` or `--client-cdhash` policy.
- Both sides enable `SO_NOSIGPIPE` and socket timeouts (`SO_RCVTIMEO` / `SO_SNDTIMEO`).
- `ProactiveCool.app` routes `SIGTERM` through `NSApplication.terminate` for instant cleanup, while the daemon's 15 s heartbeat watchdog guarantees fans return to macOS automatic control even on `SIGKILL`, crashes, or hangs.
- `ProactiveCoolDaemon` installs `SIGTERM` and `SIGINT` handlers that cancel any active watchdog, ramp timer, or thermal regulator, call `resetAuto()`, and unlink the socket before exiting.

---

## Project Structure

```text
ProactiveCool/
├── Config/
│   ├── Signing.xcconfig         # Default ad-hoc signing + optional Local.xcconfig include
│   └── Local.xcconfig.example   # Template for local Automatic signing (copy to Local.xcconfig)
├── Shared/                      # Compiled into both targets
│   ├── SMCConnection.swift      # Direct IOKit AppleSMC bridge (80-byte struct)
│   ├── SMCKeys.swift            # M5 Max fan & ambient keys + float conversion
│   ├── FanController.swift      # Dynamic die-sensor discovery, peak temp, fan control
│   └── DaemonSocket.swift       # Target temp limits, Unix-domain socket protocol, and client
├── ProactiveCool/                    # macOS SwiftUI menu bar app (unprivileged)
│   ├── ProactiveCool.swift           # @main MenuBarExtra + SIGTERM & quit auto-reset
│   ├── AppModel.swift           # @Observable state, polling, serial command sync, heartbeat, NSImage renderer
│   └── PopoverView.swift        # Popover UI (hotspot, per-fan RPM bars, Full Power / Target Temp controls)
├── ProactiveCoolDaemon/              # Root LaunchDaemon (no UI, no CLI mode)
│   ├── main.swift               # Unix-domain socket server with ramp-up, thermal loop & watchdog
│   ├── PeerAuthenticator.swift  # Kernel LOCAL_PEERTOKEN code-signature & Hardened Runtime verifier
│   └── TargetTempRegulator.swift# Pure EMA-filtered asymmetric PI regulator with slew limiting & emergency latch
└── scripts/
    ├── install-daemon.sh        # Builds & installs local.ProactiveCoolDaemon
    └── uninstall-daemon.sh      # Stops & removes local.ProactiveCoolDaemon cleanly
```

---

## Requirements

- **Apple M5** (other M-chips using `F%dmd` and `flt ` keys may work, untested)
- **macOS 27.0+**
- **Xcode** (for building from source)

---

## Disclaimer

This software writes directly to Apple SMC fan control keys via a privileged daemon. Although ProactiveCool enforces multiple safety nets (`3000 RPM` active minimum floor, `87 °C` emergency full-speed acceleration, automatic fallback on repeated sensor errors, and instant reset via quit / `SIGTERM` / 15 s watchdog), use it at your own risk.

## Acknowledgments

Inspired by [ThermalForge](https://github.com/ProducerGuy/ThermalForge) (Copyright (c) 2026 ProducerGuy, MIT License), which served as the architectural reference for the AppleSMC IOKit interface and privilege-separated LaunchDaemon design.

## License

Released under the [MIT License](LICENSE).
