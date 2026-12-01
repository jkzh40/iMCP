import AppKit

/// The grant that lets iMCP read the data that other apps keep on this Mac.
///
/// iMCP runs without App Sandbox and reads the databases of Messages, Notes, Mail,
/// Phone, Voice Memos, and Voicemail directly.
/// macOS protects those folders with Full Disk Access,
/// which only the person at the Mac can grant in System Settings.
enum FullDiskAccess {
    static let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )!

    /// The error for data that iMCP can't read without Full Disk Access.
    ///
    /// The server reports a tool's error by interpolating it,
    /// so the error describes itself with its readable message.
    struct MissingGrant: LocalizedError, CustomStringConvertible {
        /// What iMCP tried to read, such as "the Notes database".
        let data: String

        var description: String { localizedDescription }

        var errorDescription: String? {
            "iMCP can't read \(data). Turn on iMCP in System Settings > Privacy & Security > Full Disk Access, then try again."
        }
    }

    /// Explains the missing grant and offers to open the Full Disk Access settings.
    ///
    /// Only the menu-bar toggle calls this.
    /// A tool call can arrive when nobody is at the Mac, so tool calls throw ``MissingGrant`` instead.
    @MainActor
    static func showMissingGrantAlert(for error: MissingGrant) {
        let alert = NSAlert()
        alert.messageText = "Full Disk Access Required"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(settingsURL)
        }
    }
}
