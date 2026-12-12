import AppKit
import SwiftUI
import Carbon
import Darwin
import FlowCore
import FlowRuntime
import FlowMac

@main
struct CadenceMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = CadenceAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class CadenceAppDelegate: NSObject, NSApplicationDelegate {
    private var controller: AppController?
    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?
    private var powerOffObserver: NSObjectProtocol?
    private var allowExplicitTermination = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStandardMenus()
        installSignalHandlers()
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.allowExplicitTermination = true
            }
        }

        let args = ProcessInfo.processInfo.arguments
        let isIsolatedSmoke = args.contains("--smoke-secure-field")
            || args.contains("--smoke-insert")
            || args.contains("--smoke-screenshot")
        let ctrl = AppController(ownsPIDFile: !isIsolatedSmoke)
        ctrl.onRequestExplicitQuit = { [weak self] in
            self?.requestExplicitTermination()
        }
        self.controller = ctrl

        if args.contains("--smoke-pill") {
            ctrl.runSmokePillMode()
            return
        }
        if args.contains("--smoke-secure-field") {
            Task { @MainActor in
                let ok = await ctrl.runSmokeSecureFieldCheck()
                ctrl.shutdownSynchronously()
                exit(ok ? 0 : 1)
            }
            return
        }
        if args.contains("--smoke-insert") {
            let runs = Self.intArg(after: "--runs", in: args) ?? 3
            let target = Self.stringArg(after: "--target", in: args) ?? "textedit"
            let fixturePath = Self.stringArg(after: "--fixture", in: args)
            Task { @MainActor in
                let ok = await ctrl.runSmokeInsertCheck(target: target, fixturePath: fixturePath, runs: runs)
                ctrl.shutdownSynchronously()
                exit(ok ? 0 : 1)
            }
            return
        }

        if let screenshotDir = Self.stringArg(after: "--smoke-screenshot", in: args) {
            Task { @MainActor in
                let ok = await ctrl.runSmokeScreenshotRender(outputDir: screenshotDir)
                ctrl.shutdownSynchronously()
                exit(ok ? 0 : 1)
            }
            return
        }

        if args.contains("--enable-launch-at-login") {
            ctrl.setLaunchAtLogin(true)
        }
        ctrl.startNormalSession()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let obs = powerOffObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            powerOffObserver = nil
        }
        controller?.shutdownSynchronously()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if allowExplicitTermination || Self.isSystemLogoutOrShutdownEvent() {
            return .terminateNow
        }
        // Keep Scribe running silently in the background when ⌘Q is pressed (from Settings, ⌘Tab, or Dock);
        // close the Settings window cleanly instead of quitting background dictation.
        DiagnosticLogger.shared.info("app", "quit.intercepted_keep_running")
        controller?.closeSettingsWindowKeepRunning()
        return .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller?.showSettingsWindow()
        return true
    }

    @objc private func closeSettingsWindowKeepRunning() {
        DiagnosticLogger.shared.info("window", "settings.cmd_q_keep_running")
        controller?.closeSettingsWindowKeepRunning()
    }

    @objc private func quitCompletelyFromAppMenu() {
        requestExplicitTermination()
    }

    func requestExplicitTermination() {
        allowExplicitTermination = true
        controller?.shutdownSynchronously()
        NSApp.terminate(nil)
    }

    private static func isSystemLogoutOrShutdownEvent() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let reasonDesc = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else {
            return false
        }
        let reason = reasonDesc.typeCodeValue
        return reason == OSType(kAELogOut)
            || reason == OSType(kAEReallyLogOut)
            || reason == OSType(kAEShowRestartDialog)
            || reason == OSType(kAEShowShutdownDialog)
    }

    private func installStandardMenus() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Scribe")
        let closeWindowItem = NSMenuItem(title: "Close Window", action: #selector(closeSettingsWindowKeepRunning), keyEquivalent: "w")
        closeWindowItem.target = self
        appMenu.addItem(closeWindowItem)

        let keepRunningItem = NSMenuItem(title: "Close Window & Keep Running", action: #selector(closeSettingsWindowKeepRunning), keyEquivalent: "q")
        keepRunningItem.target = self
        appMenu.addItem(keepRunningItem)

        appMenu.addItem(.separator())

        let quitCompletelyItem = NSMenuItem(title: "Quit Scribe Completely", action: #selector(quitCompletelyFromAppMenu), keyEquivalent: "")
        quitCompletelyItem.target = self
        appMenu.addItem(quitCompletelyItem)

        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func installSignalHandlers() {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            self?.requestExplicitTermination()
        }
        term.resume()
        self.sigtermSource = term

        signal(SIGINT, SIG_IGN)
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intr.setEventHandler { [weak self] in
            self?.requestExplicitTermination()
        }
        intr.resume()
        self.sigintSource = intr
    }

    private static func stringArg(after flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func intArg(after flag: String, in args: [String]) -> Int? {
        stringArg(after: flag, in: args).flatMap(Int.init)
    }
}
