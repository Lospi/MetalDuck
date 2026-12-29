//
//  MenuBarController.swift
//  MetalDuck
//
//  Created by Roberto Camargo on 07/11/25.
//

import AppKit
import Foundation
import Sparkle
import SwiftUI

@Observable
class MenuBarController: NSObject, NSMenuDelegate, NSMenuItemValidation {
    private var statusItem: NSStatusItem?
    private var startItem: NSMenuItem?
    private var stopItem: NSMenuItem?
    private var errorItem: NSMenuItem?
    private var dismissErrorItem: NSMenuItem?
    private var errorSeparator: NSMenuItem?
    private var preferencesWindow: NSWindow?
    var appState: AppState
    private weak var updaterController: SPUStandardUpdaterController?
    private let alertPresenter: (String) -> Void

    /// `alertPresenter` shows an error message to the user; tests replace it to avoid a modal alert.
    init(
        appState: AppState,
        updaterController: SPUStandardUpdaterController?,
        alertPresenter: ((String) -> Void)? = nil
    ) {
        self.appState = appState
        self.updaterController = updaterController
        self.alertPresenter = alertPresenter ?? Self.presentAlert
        super.init()
        setupMenuBar()
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: "MetalDuck")
            button.image?.isTemplate = true
        }

        let menu = NSMenu()
        menu.delegate = self

        let errorItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        errorItem.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Error")
        menu.addItem(errorItem)

        let dismissErrorItem = NSMenuItem(title: "Dismiss Error", action: #selector(dismissError), keyEquivalent: "")
        dismissErrorItem.target = self
        menu.addItem(dismissErrorItem)

        let errorSeparator = NSMenuItem.separator()
        menu.addItem(errorSeparator)
        self.errorItem = errorItem
        self.dismissErrorItem = dismissErrorItem
        self.errorSeparator = errorSeparator
        updateErrorItems()

        let startItem = NSMenuItem(title: "Start Capture", action: #selector(startCapture), keyEquivalent: "")
        startItem.target = self
        menu.addItem(startItem)

        let stopItem = NSMenuItem(title: "Stop Capture", action: #selector(stopCapture), keyEquivalent: "")
        stopItem.target = self
        menu.addItem(stopItem)
        self.startItem = startItem
        self.stopItem = stopItem
        updateCaptureItems()

        menu.addItem(NSMenuItem.separator())

        let checkUpdatesItem = NSMenuItem(title: "Check for Updates...", action: #selector(checkForUpdates), keyEquivalent: "")
        checkUpdatesItem.target = self
        menu.addItem(checkUpdatesItem)

        let preferencesItem = NSMenuItem(title: "Preferences...", action: #selector(showPreferences), keyEquivalent: ",")
        preferencesItem.target = self
        menu.addItem(preferencesItem)

        menu.addItem(NSMenuItem.separator())
        
        let quitItem = NSMenuItem(title: "Quit MetalDuck", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        
        statusItem?.menu = menu
        appState.menuBarItem = statusItem
    }
    
    /// Only the action that applies right now is shown.
    private func updateCaptureItems() {
        let screenRecordingAvailable = PermissionManager.shared.isScreenRecordingAvailable
        startItem?.isHidden = appState.isCapturing
        startItem?.title = screenRecordingAvailable ? "Start Capture" : "Screen Recording Unavailable"
        stopItem?.isHidden = !appState.isCapturing
    }

    /// Shows the current capture error at the top of the menu and in the status item's tooltip.
    private func updateErrorItems() {
        let error = appState.captureError
        errorItem?.title = error.map { "Error: \($0)" } ?? ""
        for item in [errorItem, dismissErrorItem, errorSeparator] {
            item?.isHidden = error == nil
        }
        statusItem?.button?.toolTip = error ?? "MetalDuck"
    }

    /// Alerts the user about `message`. The menu shows `appState.captureError`, so set that first.
    func presentError(_ message: String) {
        updateErrorItems()
        alertPresenter(message)
    }

    /// Syncs the error menu items and status bar tooltip after `appState.captureError` changes.
    func refreshErrorDisplay() {
        updateErrorItems()
    }

    /// Runs the alert from the run loop rather than from the caller. Called directly from a main
    /// actor task, `runModal()` would block every other main actor task until it is dismissed,
    /// including the one tearing down the capture.
    private static func presentAlert(_ message: String) {
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "MetalDuck Capture Error"
                alert.informativeText = message
                alert.addButton(withTitle: "OK")
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @objc private func dismissError() {
        appState.setError(nil)
        updateErrorItems()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem === startItem {
            return PermissionManager.shared.isScreenRecordingAvailable
        }
        return true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateErrorItems()
        updateCaptureItems()
    }

    @objc private func checkForUpdates() {
        updaterController?.checkForUpdates(nil)
    }

    @objc private func startCapture() {
        NotificationCenter.default.post(name: .startCapture, object: nil)
    }
    
    @objc private func stopCapture() {
        NotificationCenter.default.post(name: .stopCapture, object: nil)
    }
    
    @objc private func showPreferences() {
        if preferencesWindow == nil {
            let contentView = PreferencesView(
                captureSettings: Binding(
                    get: { AppCoordinator.shared.captureSettings },
                    set: { AppCoordinator.shared.captureSettings = $0 }
                ),
                upscaleSettings: Binding(
                    get: { AppCoordinator.shared.upscaleSettings },
                    set: { AppCoordinator.shared.upscaleSettings = $0 }
                )
            )
            
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 550),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            
            window.contentView = NSHostingView(rootView: contentView)
            window.center()
            window.title = "MetalDuck Preferences"
            window.isReleasedWhenClosed = false
            
            preferencesWindow = window
        }
        
        preferencesWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}

extension Notification.Name {
    static let startCapture = Notification.Name("startCapture")
    static let stopCapture = Notification.Name("stopCapture")
}
