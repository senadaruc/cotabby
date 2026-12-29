import Foundation

/// File overview:
/// Says whether a focused field can be the body of a mail being written, the only place the compose
/// window's recipients are worth reading.
///
/// Pure and cheap on purpose: `FocusSnapshotResolver` asks on every focus poll of every app, and only
/// a yes leads to Accessibility reads (`ComposeRecipientReading`). It rules out other apps and
/// one-line rows; the reader still has to confirm that the field sits in a compose window.
nonisolated enum ComposeBodyPolicy {
    /// Mail's body is the web area itself (see `WebContentFieldDetector.isEditableWebArea`). Outlook's
    /// has not been measured, so the other multi-line role is let through as well.
    private static let bodyRoles: Set<String> = ["AXWebArea", "AXTextArea"]

    static func mightBeComposeBody(bundleIdentifier: String, role: String, isSecure: Bool) -> Bool {
        ConversationScopeResolver.mailBundleIdentifiers.contains(bundleIdentifier)
            && bodyRoles.contains(role) && !isSecure
    }
}
