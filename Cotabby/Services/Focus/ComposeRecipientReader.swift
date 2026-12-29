import ApplicationServices
import Foundation

/// File overview:
/// The seam between focus capture and a mail app's compose window: who the mail being written is for,
/// read from the window's own To, Cc and Bcc fields.
///
/// Why a seam: each mail app shows its recipients in its own way, and the resolver should know none of
/// them. An implementation reads the rows and hands what it saw to `ComposeRecipientParser`, which
/// decides whether that is an audience. Built by `CotabbyAppEnvironment`, held by
/// `FocusSnapshotResolver` for the app's lifetime, and asked only when `ComposeBodyPolicy` allows it.
@MainActor
protocol ComposeRecipientReading {
    /// Everyone the mail whose body is `focusedElement` goes to, or nil when that is not certain. Runs
    /// on the main actor within a focus poll, so reads must be few and bounded. The result is not
    /// cached by the caller: the recipients can change while the body keeps focus.
    func recipients(for focusedElement: AXUIElement, bundleIdentifier: String) -> ComposeRecipients?
}

/// Knows no mail app's window, so no mail has known recipients and none gets memory.
struct NoComposeRecipientReader: ComposeRecipientReading {
    func recipients(for focusedElement: AXUIElement, bundleIdentifier: String) -> ComposeRecipients? { nil }
}
