import Foundation
import AppKit
import AVFoundation
import ApplicationServices
import CoreGraphics

public struct PermissionsSnapshot: Sendable, Equatable {
    public let microphone: Bool
    public let accessibility: Bool
    public let inputMonitoring: Bool

    public var allGranted: Bool {
        microphone && accessibility
    }

    public init(microphone: Bool, accessibility: Bool, inputMonitoring: Bool) {
        self.microphone = microphone
        self.accessibility = accessibility
        self.inputMonitoring = inputMonitoring
    }
}

/// Monitors all 3 macOS TCC permissions required by Cadence (Microphone, Accessibility, Input Monitoring)
/// with deep links to System Settings and lightweight polling so hotkeys auto-start once granted.
@MainActor
public final class PermissionsMonitor {
    public private(set) var snapshot: PermissionsSnapshot
    public var onChange: ((PermissionsSnapshot) -> Void)?
    private var pollTask: Task<Void, Never>?

    public init() {
        self.snapshot = Self.currentSnapshot()
    }

    public static func currentSnapshot() -> PermissionsSnapshot {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let ax = AXIsProcessTrusted()
        let listen = ax || CGPreflightListenEventAccess()
        return PermissionsSnapshot(microphone: mic, accessibility: ax, inputMonitoring: listen)
    }

    public func refresh() -> PermissionsSnapshot {
        let next = Self.currentSnapshot()
        if next != snapshot {
            snapshot = next
            onChange?(next)
        }
        return next
    }

    /// Polls ONLY while explicitly active (e.g., while Settings is visible), stopping automatically
    /// once all permissions are granted or `maxDurationSeconds` elapses so idle CPU stays at 0%.
    public func startPollingWhileVisible(intervalSeconds: Double = 2.0, maxDurationSeconds: Double = 90.0) {
        pollTask?.cancel()
        let current = refresh()
        guard !current.allGranted else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(maxDurationSeconds))
        pollTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .seconds(intervalSeconds))
                guard !Task.isCancelled else { break }
                if self.refresh().allGranted {
                    break
                }
            }
        }
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    public func requestMicrophoneAccess() async -> Bool {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        _ = refresh()
        return granted
    }

    public func promptAccessibility() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        _ = refresh()
    }

    public func requestInputMonitoring() {
        _ = CGRequestListenEventAccess()
        _ = refresh()
    }

    public func openSystemSettingsMicrophone() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    public func openSystemSettingsAccessibility() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    public func openSystemSettingsInputMonitoring() {
        openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
    }

    public func openSystemSettingsKeyboard() {
        openURL("x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
    }

    private func openURL(_ string: String) {
        if let url = URL(string: string) {
            NSWorkspace.shared.open(url)
        }
    }
}
