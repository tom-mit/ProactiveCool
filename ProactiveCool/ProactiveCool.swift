//
//  ProactiveCool.swift
//  ProactiveCool
//
//  Menu bar app entry point and lifecycle safety reset
//

import AppKit
import Darwin
import Dispatch
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var sigtermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Route SIGTERM through NSApplication.terminate so applicationWillTerminate runs cleanly
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            NSApplication.shared.terminate(nil)
        }
        source.resume()
        sigtermSource = source
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard FileManager.default.fileExists(atPath: DaemonSocket.path) else {
            return
        }
        // Synchronously hand fans back to macOS so quitting never leaves them at max
        try? DaemonClient.send(.auto, timeoutSeconds: 1)
    }
}

@main
struct ProactiveCoolApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            PopoverView(model: model)
        } label: {
            Image(nsImage: model.menuBarImage)
                .accessibilityLabel(model.accessibilitySummary)
        }
        .menuBarExtraStyle(.window)
    }
}
