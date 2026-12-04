import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

/// Reads and prompts for macOS TCC permissions required by `VoiceInput`.
enum SystemPermissions {
    /// Returns a point-in-time snapshot of Microphone, Accessibility, and Input Monitoring permissions.
    static func snapshot() -> PermissionSnapshot {
        let micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let axGranted = AXIsProcessTrusted()
        let inputMonitoringGranted = CGPreflightListenEventAccess()
        return PermissionSnapshot(
            microphone: micGranted,
            accessibility: axGranted,
            inputMonitoring: inputMonitoringGranted
        )
    }

    /// Requests Microphone authorization if not yet determined, returning whether access is granted.
    static func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Triggers the macOS Accessibility permission prompt dialog if the process is not yet trusted.
    static func requestAccessibilityPrompt() {
        let options: NSDictionary = ["AXTrustedCheckOptionPrompt": true]
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Triggers the macOS Input Monitoring permission prompt if access is not yet granted.
    static func requestInputMonitoringPrompt() {
        _ = CGRequestListenEventAccess()
    }

    /// Opens the matching Privacy & Security pane in macOS System Settings.
    static func openSystemSettings(for kind: PermissionKind) {
        let urlString: String
        switch kind {
        case .microphone:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .accessibility:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .inputMonitoring:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        }

        guard let url = URL(string: urlString) else { return }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
        }
    }
}
