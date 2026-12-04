import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Serializable snapshot of a single `NSPasteboardItem`'s typed payloads.
struct PasteboardItemSnapshot: Equatable, Sendable {
    var representations: [String: Data]
}

/// Snapshot of all items on an `NSPasteboard` so clipboard contents can be restored after pasting.
struct PasteboardSnapshot: Equatable, Sendable {
    var items: [PasteboardItemSnapshot]

    @MainActor
    static func capture(from pasteboard: NSPasteboard = .general) -> PasteboardSnapshot {
        let capturedItems: [PasteboardItemSnapshot] = (pasteboard.pasteboardItems ?? []).compactMap { item in
            var representations: [String: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    representations[type.rawValue] = data
                }
            }
            return representations.isEmpty ? nil : PasteboardItemSnapshot(representations: representations)
        }
        return PasteboardSnapshot(items: capturedItems)
    }

    @MainActor
    func restore(to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }

        let restoredItems: [NSPasteboardItem] = items.map { snapshotItem in
            let pbItem = NSPasteboardItem()
            for (rawType, data) in snapshotItem.representations {
                pbItem.setData(data, forType: NSPasteboard.PasteboardType(rawType))
            }
            return pbItem
        }
        pasteboard.writeObjects(restoredItems)
    }
}

/// Delivers transcribed text at the active cursor via `NSPasteboard` + synthetic `Cmd+V`,
/// falling back cleanly when Accessibility is unavailable or the focused field is secure.
final class PasteController: PasteControlling, @unchecked Sendable {
    private static let virtualKeyANSI_V: CGKeyCode = 9
    private static let pasteSettleDelayNanoseconds: UInt64 = 45_000_000
    private static let pasteRestoreDelayNanoseconds: UInt64 = 350_000_000

    init() {}

    func deliver(text: String, restoreClipboard: Bool) async -> DeliveryOutcome {
        let snapshot = await MainActor.run {
            PasteboardSnapshot.capture(from: .general)
        }

        guard AXIsProcessTrusted() else {
            await MainActor.run {
                Self.writeString(text, to: .general)
            }
            return .copiedOnly(reason: "未开启辅助功能权限")
        }

        if Self.isFocusedElementSecureTextField() {
            await MainActor.run {
                Self.writeString(text, to: .general)
            }
            return .copiedOnly(reason: "当前为密码输入框，已复制到剪贴板")
        }

        let expectedChangeCount = await MainActor.run { () -> Int in
            Self.writeString(text, to: .general)
            return NSPasteboard.general.changeCount
        }

        try? await Task.sleep(nanoseconds: Self.pasteSettleDelayNanoseconds)
        Self.postCommandV()

        try? await Task.sleep(nanoseconds: Self.pasteRestoreDelayNanoseconds)

        if restoreClipboard {
            await MainActor.run {
                if NSPasteboard.general.changeCount == expectedChangeCount {
                    snapshot.restore(to: .general)
                }
            }
        }

        return .pasted
    }

    @MainActor
    private static func writeString(_ text: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private static func isFocusedElementSecureTextField() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        let focusStatus = AXUIElementCopyAttributeValue(
            systemWide,
            "AXFocusedUIElement" as CFString,
            &focusedRef
        )
        guard focusStatus == .success, let focusedRef else {
            return false
        }
        guard CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return false
        }
        let focusedElement = unsafeDowncast(focusedRef, to: AXUIElement.self)

        if stringAttribute("AXRole", on: focusedElement) == "AXSecureTextField" {
            return true
        }
        if stringAttribute("AXSubrole", on: focusedElement) == "AXSecureTextField" {
            return true
        }
        return false
    }

    private static func stringAttribute(_ attribute: String, on element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let str = value as? String else {
            return nil
        }
        return str
    }

    private static func postCommandV() {
        let source = CGEventSource(stateID: .privateState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKeyANSI_V, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKeyANSI_V, keyDown: false)
        else {
            return
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        usleep(10_000)
        keyUp.post(tap: .cghidEventTap)
    }
}
