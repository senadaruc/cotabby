import Foundation

/// File overview:
/// Decides who a mail being written is for, from what its compose window's own To, Cc and Bcc
/// fields hold.
///
/// Why pure and separate: the answer chooses whose stored mail may reach a prompt, so a mistake here
/// puts one person's history into a mail to another. The Accessibility reading
/// (`ComposeRecipientReading`) only reports what it saw in each field; whether that names an
/// audience is decided here, where every refusal is pinned by a test.
///
/// Flow: reader -> `ComposeRecipientField` per header row -> `ComposeRecipientParser` ->
/// `ComposeRecipients` on the focus snapshot -> `ConversationScopeResolver` -> memory's search.

/// Everyone a mail being written goes to: normalized addresses, sorted, without duplicates, never
/// empty. Only `ComposeRecipientParser` can make one, so a value of this type is always a complete,
/// validated audience; "not known" is nil wherever it is carried. Lives as long as the focus
/// snapshot or context that holds it.
nonisolated struct ComposeRecipients: Equatable, Hashable, Sendable {
    let addresses: [String]

    fileprivate init(addresses: [String]) {
        self.addresses = addresses
    }
}

/// What a reader saw in one header row of a compose window. "Not there", "nobody in it" and "could
/// not be read" are separate on purpose: a Cc row whose read timed out must never pass for a mail
/// without Cc, which would make the audience look smaller than it is.
nonisolated enum ComposeRecipientField: Equatable, Sendable {
    /// The window has no such row.
    case absent
    /// The row is there and holds nothing.
    case empty
    /// The read failed or timed out, or it was unclear which row or text is meant.
    case failed
    /// One entry per recipient token: the address the app gives for it, never its display name.
    case entries([String])
}

nonisolated enum ComposeRecipientParser {
    /// The audience of a mail, or nil when anything about it is in doubt. Never a partial list: one
    /// entry that is not plainly an address refuses all of them.
    ///
    /// Bcc counts, because those people read the text too. The user's own address is not taken out: a
    /// mail that copies the user then matches no stored conversation, which is safe, while taking out
    /// an address that turns out not to be theirs would shrink the audience.
    static func audience(
        to toField: ComposeRecipientField, cc ccField: ComposeRecipientField, bcc bccField: ComposeRecipientField
    ) -> ComposeRecipients? {
        // Every compose window has a To row; without one this is not the window it was taken for.
        guard toField != .absent else { return nil }
        var addresses = Set<String>()
        for field in [toField, ccField, bccField] {
            switch field {
            case .absent, .empty:
                continue
            case .failed:
                return nil
            case .entries(let entries):
                // A row with recipients that gave none contradicts itself.
                guard !entries.isEmpty else { return nil }
                for entry in entries {
                    guard let address = plainAddress(entry) else { return nil }
                    addresses.insert(address)
                }
            }
        }
        return addresses.isEmpty ? nil : ComposeRecipients(addresses: addresses.sorted())
    }

    /// `entry` lowercased when it is exactly one bare address, else nil. Nothing is extracted from
    /// around an address: in `"ayse@example.com" <mallory@example.net>` the first address is a name
    /// its owner chose. Characters are allowed by list, not refused by list, so separators, quotes,
    /// invisible marks and non-ASCII lookalikes all fail without being named. A single quote and a
    /// backtick are legal in an address but also how apps quote names, so they are refused too.
    private static func plainAddress(_ entry: String) -> String? {
        let trimmed = trimmingASCIISpaces(entry)
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[0].unicodeScalars.allSatisfy(localScalars.contains) else { return nil }
        let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ label in
            !label.isEmpty && label.unicodeScalars.allSatisfy(domainScalars.contains)
        }) else { return nil }
        return trimmed.lowercased()
    }

    /// Only U+0020: `trimmingCharacters(in: .whitespaces)` would also drop non-ASCII spaces, and an
    /// entry that holds one is not a plain address.
    private static func trimmingASCIISpaces(_ entry: String) -> String {
        var scalars = entry.unicodeScalars[...]
        while scalars.first == " " { scalars.removeFirst() }
        while scalars.last == " " { scalars.removeLast() }
        return String(scalars)
    }

    private static let letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    private static let localScalars = Set((letters + "0123456789" + ".!#$%&*+-/=?^_{|}~").unicodeScalars)
    private static let domainScalars = Set((letters + "0123456789" + "-").unicodeScalars)
}
