//
//  PopoverView.swift
//  ProactiveCool
//
//  Menu bar popover displaying live temperature, fan RPMs, and controls
//

import AppKit
import SwiftUI

struct PopoverView: View {
    var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            if let errorMessage = model.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                temperatureSection
                Divider()
                fansSection
            }

            Divider()

            controlSection

            Divider()

            HStack {
                Spacer()
                Button("Quit \u{2318}Q") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 240)
    }
    
    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?.?"
    }
    
    private var headerSection: some View {
        HStack(alignment: .center) {
            Text("ProactiveCool v\(appVersion)")
                .font(.headline)
            Spacer()
            if model.sensorCount > 0 {
                VStack(alignment: .trailing, spacing: 0) {
                    Text("\(model.sensorCount) Sensors")
                    Text("in scope")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var temperatureSection: some View {
        HStack(alignment: .center) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("Hotspot:")
                    .font(.callout)
                    .foregroundStyle(.primary)
                if let key = model.peakKey {
                    Text(key)
                        .font(.callout)
                        .foregroundStyle(.primary)
                }
            }
            Spacer()
            if let temp = model.peakTemp {
                Text(String(format: "%.1f °C", temp))
                    .font(.title2.weight(.semibold).monospacedDigit())
            } else {
                Text("-- °C")
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var fansSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(model.fanRPMs.enumerated()), id: \.offset) { index, rpm in
                let maxRPM = index < model.fanLimits.count ? Double(model.fanLimits[index].max) : 0
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Fan \(index + 1)")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(rpm) RPM")
                            .font(.callout.weight(.medium).monospacedDigit())
                    }
                    if maxRPM > 0 {
                        ProgressView(value: min(Double(rpm), maxRPM), total: maxRPM)
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    private var controlSection: some View {
        VStack(alignment: .center, spacing: 8) {
            HStack {
                Text("ProactiveCool")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Image(systemName: "arrow.right")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .accessibilityHidden(true)
                Toggle(
                    "ProactiveCool",
                    isOn: Binding(
                        get: { model.isProactiveCoolEnabled },
                        set: { model.setProactiveCoolEnabled($0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(!model.isDaemonAvailable || model.isUpdatingControlMode)
            }

            HStack(spacing: 8) {
                Text("Full Power")
                    .font(.caption.weight(!model.isTargetTempMode ? .semibold : .regular))
                    .foregroundStyle(!model.isTargetTempMode ? .primary : .secondary)
                Toggle(
                    "ProactiveCool Mode",
                    isOn: Binding(
                        get: { model.isTargetTempMode },
                        set: { model.setTargetTempMode($0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(model.isProactiveCoolEnabled && (!model.isDaemonAvailable || model.isUpdatingControlMode))
                Text("Target Temp")
                    .font(.caption.weight(model.isTargetTempMode ? .semibold : .regular))
                    .foregroundStyle(model.isTargetTempMode ? .primary : .secondary)
            }

            if model.isTargetTempMode {
                VStack(spacing: 4) {
                    HStack {
                        Text("Target")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(model.targetTempC) °C")
                            .font(.callout.weight(.medium).monospacedDigit())
                    }
                    Slider(
                        value: Binding(
                            get: { Double(model.targetTempC) },
                            set: { model.setTargetTemp(Int($0.rounded())) }
                        ),
                        in: Double(TargetTempLimits.minTempC)...Double(TargetTempLimits.maxTempC),
                        step: 1
                    )
                    .controlSize(.small)
                    HStack {
                        Text("\(TargetTempLimits.minTempC) °C")
                        Spacer()
                        Text("\(TargetTempLimits.maxTempC) °C")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                }
                .padding(.top, 2)
            }

            if let daemonError = model.daemonErrorMessage {
                Text(daemonError)
                    .font(.caption2)
                    .foregroundStyle(.red)
            } else if !model.isDaemonAvailable {
                Text("Daemon not running (local.ProactiveCoolDaemon)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text(controlStatusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }

    private var controlStatusText: String {
        guard model.isProactiveCoolEnabled else {
            return "macOS in control"
        }
        return model.isTargetTempMode ? "targeting \(model.targetTempC) °C" : "fans set to max"
    }
}
