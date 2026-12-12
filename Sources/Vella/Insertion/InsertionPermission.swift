import AppKit
import ApplicationServices

/// History records whether setup was shown—not whether macOS grants access.
@MainActor final class PermissionPromptHistory {
    private let read: () -> Bool
    private let write: () -> Void
    init(read: @escaping () -> Bool, write: @escaping () -> Void) { self.read = read; self.write = write }
    var shown: Bool { read() }
    func markShown() { write() }
    static func persistent() -> PermissionPromptHistory {
        let key = "accessibilitySetupPresented"
        return PermissionPromptHistory(
            read: {
                // Earlier Vella versions already requested setup but did not persist a flag.
                UserDefaults.standard.bool(forKey: key) || FileManager.default.fileExists(atPath: Backend.support.appendingPathComponent("permission-status.json").path)
            }, write: { UserDefaults.standard.set(true, forKey: key) })
    }
}

/// First-setup-only native prompt. All subsequent checks are silent and read live trust.
@MainActor final class InsertionPermission {
    private let isTrusted: () -> Bool
    private let prompt: () -> Void
    private let history: PermissionPromptHistory
    private let resetRecord: () -> Void
    private let showSettings: () -> Void
    var settleDelay: TimeInterval = 0.5
    init(
        isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() }, prompt: (() -> Void)? = nil,
        history: PermissionPromptHistory? = nil, resetRecord: (() -> Void)? = nil, showSettings: (() -> Void)? = nil
    ) {
        self.isTrusted = isTrusted
        self.history = history ?? PermissionPromptHistory.persistent()
        self.resetRecord = resetRecord ?? InsertionPermission.resetOwnAccessibilityRecord
        self.showSettings = showSettings ?? InsertionPermission.openAccessibilitySettings
        self.prompt =
            prompt ?? {
                let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            }
    }
    var granted: Bool { isTrusted() }
    @discardableResult func ensure() -> Bool {
        if isTrusted() { history.markShown(); return true }
        if !history.shown {
            history.markShown() // Persist before showing UI, including across interrupted launches.
            prompt()
        }
        return isTrusted()
    }
    /// The explicit "allow Vella" click. macOS keeps an Accessibility row's code requirement from the build that
    /// first registered it, and the System Settings switch only flips that row: after a signing change (an Apple
    /// Development or ad-hoc build, then the release identity) the switch shows on while every check fails. While
    /// untrusted, Vella clears its own row first (nothing is lost: it does not work), asks macOS again so a fresh row
    /// is registered for this build, then opens the pane where it now appears with the current signature.
    func openSettings() {
        // Trust can lag a fresh switch-on by a moment; ask twice so a just-granted row is never cleared.
        if !isTrusted(), !trustedAfterSettling() {
            resetRecord()
            history.markShown()
            prompt()
        }
        // Settings opens only through this explicit menu action, never an automatic retry.
        showSettings()
    }
    private func trustedAfterSettling() -> Bool {
        Thread.sleep(forTimeInterval: settleDelay)
        return isTrusted()
    }
    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
    /// Clears only this app's own Accessibility row; `tccutil` needs no privileges for the caller's bundle.
    static func resetOwnAccessibilityRecord() {
        guard let bundleID = Bundle.main.bundleIdentifier, bundleID.hasPrefix("dev.vella.") else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", bundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return }
        // tccutil answers in milliseconds; never hold the menu action longer than a few seconds.
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning { process.terminate() }
    }
}
